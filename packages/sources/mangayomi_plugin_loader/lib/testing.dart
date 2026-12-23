/// Test and tooling support for `mangayomi_plugin_loader`.
library;

import 'package:mangayomi_plugin_loader/src/provider.dart';
import 'package:unisource_api/unisource_api.dart';

/// A [MangayomiTrustCheck] backed by a simple yes/no callback (for tests and
/// capture tooling).
MangayomiTrustCheck yesNoMangayomiTrust(Future<bool> Function(Uri trustKey, String fingerprint) decide) =>
    (Uri key, String fingerprint) async =>
        await decide(key, fingerprint) ? null : const TrustFailure(TrustFailureReason.refused, 'not trusted');
