# Mangayomi Upstream Compatibility Baseline

This document stamps the upstream Mangayomi extension runtime API baseline
targeted by `mangayomi_plugin_loader` so future upstream updates can be audited
mechanically.

- **Targeted Mangayomi `appMinVerReq` baseline:** `0.6.0` (constant `supportedMangayomiVersion` in `lib/src/catalog/catalog.dart`)
- **Reference upstream layout:** `lib/eval/{javascript,dart,model}` and `lib/services/anime_extractors/`
- **Core shared packages aligned with upstream:**
  - `d4rt` (Dart extension interpreter, `sourceCodeLanguage: 0`)
  - `html` + `pseudom` + `xpath_selector_html_parser` (DOM + Jsoup pseudo-selectors + XPath)
  - `js_packer` (Dean Edwards `p.a.c.k.e.r.`)
  - `intl` (`parseDates` locale & relative date parsing)
  - `quickjs` via `js_source_runtime` (JavaScript extension interpreter, `sourceCodeLanguage: 1`)

## Checking Parity Against a Local Upstream Checkout

Run the parity checker against any local Mangayomi checkout:

```bash
dart run packages/sources/mangayomi_plugin_loader/tool/check_upstream_parity.dart /path/to/mangayomi
```

The script compares upstream's `lib/eval/javascript/` message handlers,
`lib/eval/dart/bridge/` registered classes/top-level functions, and `MProvider`
methods against `mangayomi_plugin_loader`, printing any newly added upstream
APIs.
