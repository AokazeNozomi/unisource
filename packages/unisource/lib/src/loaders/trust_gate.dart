import 'package:source_runtime/source_contracts.dart';

/// Host-supplied trust policy deciding whether a signed or fingerprinted
/// repository artifact may be admitted for `(ecosystem, trustKey, fingerprint)`.
abstract interface class UnisourceTrustGate {
  Future<TrustFailure?> check(String ecosystem, Uri trustKey, String fingerprint);
}

/// Trust gate that admits any fingerprint (appropriate when the host already
/// relies on explicit user-added repository URLs or offline tests).
final class AllowAllTrustGate implements UnisourceTrustGate {
  const AllowAllTrustGate();

  @override
  Future<TrustFailure?> check(String ecosystem, Uri trustKey, String fingerprint) async => null;
}

/// Overlays missing keys from [defaults] under [user]'s explicit values.
SettingsSnapshot settingsWithDefaults(SettingsSnapshot user, Map<String, Object> defaults) {
  if (defaults.isEmpty) return user;
  final merged = <String, Object>{...defaults, ...user.values};
  return SettingsSnapshot(
    values: merged,
    secrets: user.secrets,
    sources: user.sources,
    revisionAllowlist: user.revisionAllowlist,
  );
}
