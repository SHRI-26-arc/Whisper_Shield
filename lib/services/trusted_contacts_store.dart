import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Normalizes phone numbers for SMS and WhatsApp (`wa.me`):
/// 1. Removes spaces, dashes, brackets, `+`, and all non-digits.
/// 2. Strips leading `0`s.
/// 3. If 10 digits, prepends `91` (India country code).
/// 4. If it already starts with `91` (12 digits total), does NOT prepend again.
///
/// Example outputs:
/// - `+91 98765-43210` -> `919876543210`
/// - `09876543210`     -> `919876543210`
/// - `9876543210`      -> `919876543210`
/// - `919876543210`    -> `919876543210`
String normalizePhoneNumber(String raw) {
  var digits = raw.replaceAll(RegExp(r'[^0-9]'), '');
  digits = digits.replaceFirst(RegExp(r'^0+'), '');

  if (digits.length == 10) {
    return '91$digits';
  }
  if (digits.length == 12 && digits.startsWith('91')) {
    return digits;
  }
  return digits;
}

class TrustedContact {
  final String id;
  final String name;
  final String phone;

  const TrustedContact({
    required this.id,
    required this.name,
    required this.phone,
  });

  /// Normalized digits-only phone (`919XXXXXXXXX` for Indian numbers).
  String get normalizedPhone => normalizePhoneNumber(phone);

  bool get hasValidPhone {
    final cleaned = normalizedPhone;
    return cleaned.length >= 10 && cleaned.length <= 15;
  }

  /// For SMS recipients (`+919XXXXXXXXX` for 12-digit numbers starting with 91,
  /// otherwise normalized digits).
  String get smsPhone {
    final normalized = normalizedPhone;
    if (normalized.length == 12 && normalized.startsWith('91')) {
      return '+$normalized';
    }
    return normalized;
  }

  /// Digits-only number string for `https://wa.me/<digits>`.
  String get whatsAppPhone => normalizedPhone;

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'phone': normalizedPhone.isNotEmpty ? normalizedPhone : phone,
      };

  factory TrustedContact.fromJson(Map<String, dynamic> json) {
    return TrustedContact(
      id: json['id'].toString(),
      name: json['name'].toString(),
      phone: normalizePhoneNumber(json['phone'].toString()),
    );
  }
}

/// Single source of truth for loading/saving trusted contacts.
/// Uses SharedPreferences `setStringList` / `getStringList` everywhere so
/// TrustedContactsScreen and EmergencyService always match.
class TrustedContactsStore {
  static const String storageKey = 'whisper_shield_trusted_contacts';

  const TrustedContactsStore();

  Future<List<TrustedContact>> loadContacts() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getStringList(storageKey) ?? const <String>[];

    final contacts = <TrustedContact>[];
    for (final item in saved) {
      try {
        final decoded = jsonDecode(item);
        if (decoded is Map<String, dynamic>) {
          contacts.add(TrustedContact.fromJson(decoded));
        } else if (decoded is Map) {
          contacts.add(
            TrustedContact.fromJson(Map<String, dynamic>.from(decoded)),
          );
        }
      } catch (_) {
        // Skip malformed entries rather than breaking emergency loading.
      }
    }

    return contacts;
  }

  Future<List<TrustedContact>> loadValidContacts() async {
    final contacts = await loadContacts();
    return contacts.where((contact) => contact.hasValidPhone).toList();
  }

  Future<void> saveContacts(List<TrustedContact> contacts) async {
    final prefs = await SharedPreferences.getInstance();
    final normalizedContacts = contacts.map((contact) {
      return TrustedContact(
        id: contact.id,
        name: contact.name.trim(),
        phone: normalizePhoneNumber(contact.phone),
      );
    }).toList();

    await prefs.setStringList(
      storageKey,
      normalizedContacts
          .map((contact) => jsonEncode(contact.toJson()))
          .toList(),
    );
  }
}
