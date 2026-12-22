import 'package:mangayomi_plugin_loader/src/models/source_preference.dart';
import 'package:source_runtime/source_contracts.dart';

/// Session-scoped Mangayomi preference store backing both JS
/// (`SharedPreferences.get`/`getString`/`setString`) and Dart
/// (`getPreferenceValue`/`getPrefStringValue`).
///
/// Strictly scoped to a single opened package; re-seeded on `updateSettings`.
/// Secret values from [SettingsSnapshot] stay in session memory only, and
/// runtime `setString` calls on secret-like keys are reported via [onSecret]
/// so the host redactor masks them in logs.
final class MangayomiPreferencesStore {
  MangayomiPreferencesStore({
    required this.sourceId,
    SettingsSnapshot? initialSettings,
    this.onSecret,
  }) {
    if (initialSettings != null) applySettings(initialSettings);
  }

  final String sourceId;
  final void Function(String secret)? onSecret;

  final Map<String, Object?> _defaults = <String, Object?>{};
  final Map<String, Object> _values = <String, Object>{};
  final Map<String, String> _secrets = <String, String>{};
  final Map<String, String> _runtimeStrings = <String, String>{};

  /// Seeds defaults declared by `getSourcePreferences()`.
  void seedDefaults(List<SourcePreference> preferences) {
    _defaults.clear();
    for (final pref in preferences) {
      final String? key = pref.key;
      if (key == null || key.isEmpty) continue;
      _defaults[key] = pref.defaultValue;
    }
  }

  /// Replaces settings from [snapshot] and clears ephemeral runtime writes.
  void applySettings(SettingsSnapshot snapshot) {
    _values
      ..clear()
      ..addAll(snapshot.valuesFor(sourceId));
    _secrets
      ..clear()
      ..addAll(snapshot.secretsFor(sourceId));
    _runtimeStrings.clear();
    for (final String secret in snapshot.allSecretValues) {
      if (secret.isNotEmpty) onSecret?.call(secret);
    }
  }

  /// Mangayomi `SharedPreferences().get(key)` / `getPreferenceValue(id, key)`.
  Object? get(String key) {
    if (_secrets.containsKey(key)) return _secrets[key];
    if (_values.containsKey(key)) return _values[key];
    if (_runtimeStrings.containsKey(key)) return _runtimeStrings[key];
    return _defaults[key];
  }

  /// Mangayomi `SharedPreferences().getString(key, defaultValue)`.
  String getString(String key, String defaultValue) {
    if (_runtimeStrings.containsKey(key)) return _runtimeStrings[key]!;
    if (_secrets.containsKey(key)) return _secrets[key]!;
    final Object? configured = _values[key];
    if (configured != null) return configured.toString();
    final Object? def = _defaults[key];
    if (def != null) return def.toString();
    return defaultValue;
  }

  /// Mangayomi `SharedPreferences().setString(key, value)`.
  bool setString(String key, String value) {
    _runtimeStrings[key] = value;
    if (isSecretLikeSettingKey(key) && value.isNotEmpty) {
      onSecret?.call(value);
    }
    return true;
  }
}
