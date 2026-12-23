/// Pure-Dart environment scrubbing helpers (KTD9/L5).
///
/// Shared by `unisource_runner` and `unisource_webview` so child worker and
/// browser helper processes never inherit parent credentials, proxies, or
/// loader variables.
library;

/// Variables a worker or helper may inherit from the parent environment.
/// Everything else (tokens, home and backup paths, proxies with credentials) is
/// dropped. `SystemRoot` and `windir` are required for Windows processes.
const List<String> defaultEnvironmentAllowlist = <String>[
  'SystemRoot',
  'windir',
  'TEMP',
  'TMP',
  'TMPDIR',
  'LANG',
  'LC_ALL',
  'LC_CTYPE',
  'TZ',
];

/// Builds a scrubbed child environment map from [parent]: only variables named
/// in [allow] are copied, plus [extra]. When [caseInsensitive] is `true`
/// (Windows), allowlist lookups match parent keys case-insensitively.
Map<String, String> scrubEnvironmentMap({
  required Map<String, String> parent,
  Map<String, String> extra = const <String, String>{},
  Iterable<String> allow = defaultEnvironmentAllowlist,
  bool caseInsensitive = false,
}) {
  final Map<String, String>? byUpper = caseInsensitive
      ? <String, String>{
          for (final MapEntry<String, String> e in parent.entries) e.key.toUpperCase(): e.value,
        }
      : null;
  return <String, String>{
    for (final String name in allow)
      if (byUpper != null ? byUpper[name.toUpperCase()] : parent[name] case final String value) name: value,
    ...extra,
  };
}
