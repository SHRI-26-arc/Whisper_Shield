import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:whisper_shield/models/emergency_incident.dart';
import 'package:whisper_shield/services/audio_upload_service.dart';
import 'package:whisper_shield/services/trusted_contacts_store.dart';

class _FakeUploadBackend implements AudioUploadBackend {
  bool shouldSucceed;
  int calls = 0;

  _FakeUploadBackend({required this.shouldSucceed});

  @override
  String get name => 'FakeBackend';

  @override
  Future<AudioUploadResult> upload({
    required String incidentId,
    required String filePath,
    required DateTime recordedAt,
    int? alertId,
  }) async {
    calls++;
    return AudioUploadResult(
      success: shouldSucceed,
      statusCode: shouldSucceed ? 201 : 503,
      message: shouldSucceed ? 'ok' : 'offline',
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('TrustedContactsStore normalizes Indian phone numbers to 919XXXXXXXXX',
      () async {
    expect(normalizePhoneNumber('+91 98765-43210'), '919876543210');
    expect(normalizePhoneNumber('(0)98765 43210'), '919876543210');
    expect(normalizePhoneNumber('09876543210'), '919876543210');
    expect(normalizePhoneNumber('9876543210'), '919876543210');
    expect(normalizePhoneNumber('919876543210'), '919876543210');
    expect(normalizePhoneNumber('0091 9876543210'), '919876543210');

    const store = TrustedContactsStore();
    await store.saveContacts(const [
      TrustedContact(id: '1', name: 'Mom', phone: '+91 98765-43210'),
      TrustedContact(id: '2', name: 'Invalid', phone: '123'),
      TrustedContact(id: '3', name: 'Sister', phone: '09123456789'),
    ]);

    final all = await store.loadContacts();
    final valid = await store.loadValidContacts();

    expect(all.length, 3);
    expect(valid.length, 2);
    expect(valid.map((c) => c.whatsAppPhone).toList(), [
      '919876543210',
      '919123456789',
    ]);
    expect(valid.map((c) => c.smsPhone).toList(), [
      '+919876543210',
      '+919123456789',
    ]);
  });

  test('EmergencyIncident serializes and preserves ACTIVE/ENDED state', () {
    final now = DateTime.utc(2026, 12, 28, 12, 0, 0);
    final incident = EmergencyIncident(
      incidentId: 'ws_123_abc',
      triggerSource: EmergencyTriggerSource.secretPhrase,
      startedAt: now,
      status: IncidentStatus.active,
      initialLocation: IncidentLocation(
        latitude: 28.6139,
        longitude: 77.2090,
        accuracy: 10.5,
        timestamp: now,
      ),
    );

    final restored = EmergencyIncident.fromJson(incident.toJson());
    expect(restored.incidentId, 'ws_123_abc');
    expect(restored.status, IncidentStatus.active);
    expect(restored.triggerSource, EmergencyTriggerSource.secretPhrase);
    expect(restored.initialLocation?.latitude, 28.6139);
    expect(restored.initialLocation?.googleMapsUrl, contains('28.6139,77.209'));
  });

  test('AudioUploadQueue keeps local file on failure and deletes on success',
      () async {
    final tempDir = await Directory.systemTemp.createTemp('ws_queue_test');
    final audioFile = File('${tempDir.path}/test.m4a');
    await audioFile.writeAsBytes([1, 2, 3, 4]);

    final backend = _FakeUploadBackend(shouldSucceed: false);
    final queue = AudioUploadQueue(backend: backend);

    await queue.enqueue(
      incidentId: 'ws_1',
      filePath: audioFile.path,
      recordedAt: DateTime.now().toUtc(),
    );

    // Fail pass: file MUST stay on disk and in queue.
    final failResult = await queue.processQueue();
    expect(failResult.succeeded, 0);
    expect(failResult.failed, 1);
    expect(failResult.remaining, 1);
    expect(await audioFile.exists(), isTrue);

    // Success pass: file is deleted ONLY after confirmed upload.
    backend.shouldSucceed = true;
    final okResult = await queue.processQueue();
    expect(okResult.succeeded, 1);
    expect(okResult.failed, 0);
    expect(okResult.remaining, 0);
    expect(await audioFile.exists(), isFalse);

    await tempDir.delete(recursive: true);
  });
}
