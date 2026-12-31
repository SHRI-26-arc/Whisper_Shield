import 'package:shared_preferences/shared_preferences.dart';

/// Stores the SOS user's OWN display name (shown in the first SOS SMS).
///
/// Saved in SharedPreferences under the key `user_name`. Either Hindi or
/// English text is fine — only surrounding/duplicate whitespace is normalised.
class UserNameStore {
  const UserNameStore();

  static const String _key = 'user_name';

  /// Collapses runs of whitespace and trims the ends.
  static String _normalize(String value) =>
      value.trim().replaceAll(RegExp(r'\s+'), ' ');

  /// Returns the saved name (empty string when none has been saved).
  Future<String> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return _normalize(prefs.getString(_key) ?? '');
    } catch (_) {
      return '';
    }
  }

  /// Persists the trimmed/normalised [name]. An empty value clears it.
  Future<void> save(String name) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, _normalize(name));
  }
}
