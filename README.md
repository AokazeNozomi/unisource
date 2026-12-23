<p align="center">
  <img src="./docs/images/hero-banner.jpg" alt="unisource" width="800" />
</p>

<p align="center">
  <a href="https://github.com/AokazeNozomi/unisource/actions/workflows/ci.yml"><img src="https://github.com/AokazeNozomi/unisource/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="./LICENSE.md"><img src="https://img.shields.io/github/license/AokazeNozomi/unisource" alt="License" /></a>
</p>

**unisource** is a free and open source Dart and Flutter SDK that provides one unified API surface and runtime across multiple extension ecosystems. It bridges **Aidoku**, **Paperback**, **Mangayomi**, and **Tachiyomi / Mihon / Aniyomi** extensions for host apps like **[KomaPort](https://github.com/AokazeNozomi/komaport)**.

> **Note:** `unisource` is a developer runtime and SDK. It does not bundle any extensions, repositories, or copyrighted media.

## Current Features

- Query manga, comics, novels, anime, video, audio, and games through one unified API.
- Import per-ecosystem libraries directly when you need native Aidoku, Paperback, Mangayomi, or Tachiyomi access.
- Execute WebAssembly, QuickJS, Dart, and isolated JVM extensions from a single Dart workspace.
- Fetch catalogs, download artifacts, and cache verified extension packages locally across platforms.
- Resolve Cloudflare and web challenges through pluggable native WebView bridges on desktop and mobile.
- Communicate with out-of-process extension workers over a versioned, length-prefixed protobuf protocol.
- Enforce structured outcomes, cooperative cancellation, and capability checks on every runtime call.
- Redact credentials and sensitive headers automatically across runtime logs and diagnostics.

With more features on the way! Check out the [issue tracker](../../issues) to see what's been requested.

## Getting Started

Add `unisource` as a git dependency in your `pubspec.yaml` (see [docs/libraries.md](./docs/libraries.md) for all entrypoints):

```yaml
dependencies:
  unisource:
    git:
      url: https://github.com/AokazeNozomi/unisource.git
      path: packages/unisource
```

## Support

- Bug reports and feature requests can be submitted via [GitHub Issues](../../issues).

## Contributing

Contributions are welcome! To run checks locally:

```bash
flutter pub get
dart analyze --fatal-infos packages/unisource packages/unisource_api packages/unisource_runner
(cd packages/unisource && dart test) && (cd packages/unisource_api && dart test) && (cd packages/unisource_runner && dart test)
```

## License

Licensed under the [MIT License](./LICENSE.md).
