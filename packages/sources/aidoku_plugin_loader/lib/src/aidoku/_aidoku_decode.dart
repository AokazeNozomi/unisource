// Shared postcard deserialization helpers used by both the native and web
// AidokuPlugin implementations.
// ignore_for_file: library_private_types_in_public_api
import 'dart:convert';
import 'dart:typed_data';

import 'package:aidoku_plugin_loader/src/codec/postcard_reader.dart';
import 'package:aidoku_plugin_loader/src/codec/postcard_writer.dart';
import 'package:aidoku_plugin_loader/src/models/chapter.dart';
import 'package:aidoku_plugin_loader/src/models/filter.dart';
import 'package:aidoku_plugin_loader/src/models/manga.dart';
import 'package:aidoku_plugin_loader/src/models/page.dart';

export '_aidoku_decode_filters.dart';
export '_aidoku_decode_home.dart';
export '_aidoku_decode_settings.dart';

// ---------------------------------------------------------------------------
// Encoding helpers
// ---------------------------------------------------------------------------

/// Encode query as raw UTF-8 bytes (stored as a BytesResource RID).
Uint8List encodeQuery(String query) => Uint8List.fromList(utf8.encode(query));

/// Encode a List<String> as a postcard Vec<String>.
/// Used to seed source languages into WASM defaults.
Uint8List encodeStringList(List<String> values) {
  final w = PostcardWriter();
  w.writeList(values, (String s, PostcardWriter pw) => pw.writeString(s));
  return w.bytes;
}

/// Encode a minimal Manga struct (postcard) with only the key field set.
/// Used to pass a manga descriptor RID to WASM functions like `get_manga_update`.
/// Field order matches the Rust `Manga` struct in aidoku-rs structs/mod.rs.
Uint8List encodeMangaKey(String key) {
  final w = PostcardWriter();
  w.writeString(key); // key: String
  w.writeString(''); // title: String
  w.writeU8(0); // cover: None (Option<String>)
  w.writeU8(0); // artists: None (Option<Vec<String>>)
  w.writeU8(0); // authors: None (Option<Vec<String>>)
  w.writeU8(0); // description: None (Option<String>)
  w.writeU8(0); // url: None (Option<String>)
  w.writeU8(0); // tags: None (Option<Vec<String>>)
  w.writeVarInt(0); // status: Unknown
  w.writeVarInt(0); // content_rating: Safe
  w.writeVarInt(0); // viewer: Default
  w.writeVarInt(0); // update_strategy: Default
  w.writeU8(0); // next_update_time: None (Option<i64>)
  w.writeU8(0); // chapters: None (Option<Vec<Chapter>>)
  return w.bytes;
}

/// Encode a full Manga struct (postcard) with all fields populated.
/// Used to pass a manga descriptor RID to WASM functions like `get_page_list`.
Uint8List encodeManga(Manga m) {
  final w = PostcardWriter();
  w.writeString(m.key); // key: String
  w.writeString(m.title); // title: String
  w.writeOption(m.coverUrl, (String v, PostcardWriter pw) => pw.writeString(v)); // cover: Option<String>
  w.writeOption(
    m.artists.isEmpty ? null : m.artists,
    (List<String> v, PostcardWriter pw) => pw.writeList(v, (String s, PostcardWriter pw2) => pw2.writeString(s)),
  ); // artists: Option<Vec<String>>
  w.writeOption(
    m.authors.isEmpty ? null : m.authors,
    (List<String> v, PostcardWriter pw) => pw.writeList(v, (String s, PostcardWriter pw2) => pw2.writeString(s)),
  ); // authors: Option<Vec<String>>
  w.writeOption(m.description, (String v, PostcardWriter pw) => pw.writeString(v)); // description: Option<String>
  w.writeOption(m.url, (String v, PostcardWriter pw) => pw.writeString(v)); // url: Option<String>
  w.writeOption(
    m.tags.isEmpty ? null : m.tags,
    (List<String> v, PostcardWriter pw) => pw.writeList(v, (String s, PostcardWriter pw2) => pw2.writeString(s)),
  ); // tags: Option<Vec<String>>
  w.writeVarInt(m.status.index); // status: varint
  w.writeVarInt(m.contentRating.index); // content_rating: varint
  w.writeVarInt(0); // viewer: Default
  w.writeVarInt(0); // update_strategy: Default
  w.writeU8(0); // next_update_time: None (Option<i64>)
  w.writeU8(0); // chapters: None (Option<Vec<Chapter>>) — omit to avoid circular encoding
  return w.bytes;
}

/// Encode a full Chapter struct (postcard) with all fields populated.
/// Used to pass a chapter descriptor RID to WASM functions like `get_page_list`.
Uint8List encodeChapter(Chapter ch) {
  final w = PostcardWriter();
  w.writeString(ch.key); // key: String
  w.writeOption(ch.title, (String v, PostcardWriter pw) => pw.writeString(v)); // title: Option<String>
  w.writeOption(ch.chapterNumber, (double v, PostcardWriter pw) => pw.writeF32(v)); // chapter_number: Option<f32>
  w.writeOption(ch.volumeNumber, (double v, PostcardWriter pw) => pw.writeF32(v)); // volume_number: Option<f32>
  final DateTime? dateUploaded = ch.dateUploaded;
  w.writeOption(
    dateUploaded != null ? dateUploaded.millisecondsSinceEpoch ~/ 1000 : null,
    (int v, PostcardWriter pw) => pw.writeI64(v),
  ); // date_uploaded: Option<i64> (seconds)
  w.writeOption(
    ch.scanlators.isEmpty ? null : ch.scanlators,
    (List<String> v, PostcardWriter pw) => pw.writeList(v, (String s, PostcardWriter pw2) => pw2.writeString(s)),
  ); // scanlators: Option<Vec<String>>
  w.writeOption(ch.url, (String v, PostcardWriter pw) => pw.writeString(v)); // url: Option<String>
  w.writeOption(ch.language, (String v, PostcardWriter pw) => pw.writeString(v)); // language: Option<String>
  w.writeU8(0); // thumbnail: None (Option<String>)
  w.writeBool(false); // locked: bool
  return w.bytes;
}

/// Encode a minimal Chapter struct (postcard) with only the key field set.
/// Used to pass a chapter descriptor RID to WASM functions like `get_page_list`.
/// Field order matches the Rust `Chapter` struct in aidoku-rs structs/mod.rs.
Uint8List encodeChapterKey(String key) {
  final w = PostcardWriter();
  w.writeString(key); // key: String
  w.writeU8(0); // title: None (Option<String>)
  w.writeU8(0); // chapter_number: None (Option<f32>)
  w.writeU8(0); // volume_number: None (Option<f32>)
  w.writeU8(0); // date_uploaded: None (Option<i64>)
  w.writeU8(0); // scanlators: None (Option<Vec<String>>)
  w.writeU8(0); // url: None (Option<String>)
  w.writeU8(0); // language: None (Option<String>)
  w.writeU8(0); // thumbnail: None (Option<String>)
  w.writeBool(false); // locked: bool
  return w.bytes;
}

// ---------------------------------------------------------------------------
// Listing struct (used by get_listings / get_manga_list)
// ---------------------------------------------------------------------------

/// An Aidoku source listing (browse category).
class AidokuListing {
  const AidokuListing({required this.id, required this.name, required this.kind});
  final String id;
  final String name;
  final int kind; // 0 = Default, 1 = List
}

/// Decode a postcard Vec<Listing> returned by `get_listings`.
List<AidokuListing> decodeListings(PostcardReader r) {
  return r.readList(() {
    final String id = r.readString();
    final String name = r.readString();
    final int kind = r.readVarInt();
    return AidokuListing(id: id, name: name, kind: kind);
  });
}

/// Encode an [AidokuListing] as postcard bytes for passing as a descriptor RID.
Uint8List encodeListing(AidokuListing listing) {
  final w = PostcardWriter();
  w.writeString(listing.id);
  w.writeString(listing.name);
  w.writeVarInt(listing.kind);
  return w.bytes;
}

/// Encode filter list as Aidoku v0.7 postcard `Vec<FilterValue>` bytes.
///
/// Discriminants match `aidoku::FilterValue`:
/// - `0`: `Text { id: String, value: String }`
/// - `1`: `Sort { id: String, index: i32, ascending: bool }`
/// - `2`: `Check { id: String, value: i32 }`
/// - `3`: `Select { id: String, value: String }`
/// - `4`: `MultiSelect { id: String, included: Vec<String>, excluded: Vec<String> }`
/// - `5`: `Range { id: String, from: Option<f32>, to: Option<f32> }`
Uint8List encodeFilters(List<FilterValue> filters) {
  final List<FilterValue> encodable = filters.where((FilterValue f) => f.type != FilterType.group).toList();
  final w = PostcardWriter();
  w.writeList(encodable, (FilterValue f, PostcardWriter pw) {
    final Object? v = f.value;
    switch (f.type) {
      case FilterType.text:
        pw
          ..writeVarInt(0)
          ..writeString(f.name)
          ..writeString(v?.toString() ?? '');
      case FilterType.sort:
        var index = 0;
        var ascending = false;
        if (v is int) {
          index = v;
        } else if (v is Map<Object?, Object?>) {
          final Object? rawIdx = v['index'] ?? v['id'];
          if (rawIdx is int) {
            index = rawIdx;
          } else if (rawIdx is String) {
            index = int.tryParse(rawIdx) ?? 0;
          }
          ascending = v['ascending'] == true;
        }
        pw
          ..writeVarInt(1)
          ..writeString(f.name)
          ..writeSignedVarInt(index)
          ..writeBool(ascending);
      case FilterType.check:
        final int state = switch (v) {
          final int n => n,
          true || 'include' || 'included' => 1,
          'exclude' || 'excluded' => 2,
          _ => 0,
        };
        pw
          ..writeVarInt(2)
          ..writeString(f.name)
          ..writeSignedVarInt(state);
      case FilterType.select:
        pw
          ..writeVarInt(3)
          ..writeString(f.name)
          ..writeString(v?.toString() ?? '');
      case FilterType.multiSelect:
        final included = <String>[];
        final excluded = <String>[];
        if (v is List<Object?>) {
          for (final Object? item in v) {
            if (item != null) included.add(item.toString());
          }
        } else if (v is Map<Object?, Object?>) {
          for (final Object? item in v['include'] as List<Object?>? ?? const <Object?>[]) {
            if (item != null) included.add(item.toString());
          }
          for (final Object? item in v['included'] as List<Object?>? ?? const <Object?>[]) {
            if (item != null) included.add(item.toString());
          }
          for (final Object? item in v['exclude'] as List<Object?>? ?? const <Object?>[]) {
            if (item != null) excluded.add(item.toString());
          }
          for (final Object? item in v['excluded'] as List<Object?>? ?? const <Object?>[]) {
            if (item != null) excluded.add(item.toString());
          }
        }
        pw
          ..writeVarInt(4)
          ..writeString(f.name)
          ..writeList(included, (String s, PostcardWriter p) => p.writeString(s))
          ..writeList(excluded, (String s, PostcardWriter p) => p.writeString(s));
      case FilterType.range:
        double? from;
        double? to;
        if (v is Map<Object?, Object?>) {
          from = (v['from'] as num?)?.toDouble();
          to = (v['to'] as num?)?.toDouble();
        }
        pw
          ..writeVarInt(5)
          ..writeString(f.name)
          ..writeOption(from, (double n, PostcardWriter p) => p.writeF32(n))
          ..writeOption(to, (double n, PostcardWriter p) => p.writeF32(n));
      case FilterType.group:
        break;
    }
  });
  return w.bytes;
}

// ---------------------------------------------------------------------------
// Decoding helpers
// ---------------------------------------------------------------------------

MangaPageResult decodeMangaPageResult(PostcardReader r) {
  final List<Manga> manga = r.readList(() => decodeManga(r));
  final bool hasNextPage = r.readBool();
  return MangaPageResult(manga: manga, hasNextPage: hasNextPage);
}

Manga decodeManga(PostcardReader r) {
  final String key = r.readString();
  final String title = r.readString();
  final String? cover = r.readOption(r.readString);
  final List<String>? artists = r.readOption(() => r.readList(r.readString));
  final List<String>? authors = r.readOption(() => r.readList(r.readString));
  final String? description = r.readOption(r.readString);
  final String? url = r.readOption(r.readString);
  final List<String>? tags = r.readOption(() => r.readList(r.readString));
  final int statusIdx = r.readVarInt();
  final MangaStatus status = MangaStatus.values[statusIdx.clamp(0, MangaStatus.values.length - 1)];
  final int ratingIdx = r.readVarInt();
  final ContentRating rating = ContentRating.values[ratingIdx.clamp(0, ContentRating.values.length - 1)];
  r.readVarInt(); // viewer (not in our model)
  r.readVarInt(); // update_strategy (not in our model)
  r.readOption(r.readI64); // next_update_time (not in our model)
  final List<Chapter> chapters = r.readOption(() => r.readList(() => decodeChapter(r))) ?? <Chapter>[];

  return Manga(
    key: key,
    title: title,
    coverUrl: cover,
    authors: authors ?? <String>[],
    artists: artists ?? <String>[],
    description: description,
    tags: tags ?? <String>[],
    status: status,
    contentRating: rating,
    chapters: chapters,
    url: url,
  );
}

Chapter decodeChapter(PostcardReader r) {
  final String key = r.readString();
  final String? title = r.readOption(r.readString);
  final double? chapterNum = r.readOption(r.readF32);
  final double? volumeNum = r.readOption(r.readF32);
  final int? dateUploadedSecs = r.readOption(r.readI64);
  final List<String>? scanlators = r.readOption(() => r.readList(r.readString));
  final String? url = r.readOption(r.readString);
  final String? language = r.readOption(r.readString);
  r.readOption(r.readString); // thumbnail (not in our model)
  r.readBool(); // locked (not in our model)

  return Chapter(
    key: key,
    title: title,
    chapterNumber: chapterNum,
    volumeNumber: volumeNum,
    dateUploaded: dateUploadedSecs != null
        ? DateTime.fromMillisecondsSinceEpoch(dateUploadedSecs * 1000, isUtc: true)
        : null,
    scanlators: scanlators ?? <String>[],
    language: language,
    url: url,
  );
}

/// Decode a list of [Page] objects from a postcard result buffer.
///
/// Aidoku Page struct layout (postcard serialization):
///   content: PageContent enum (varint variant index + variant data)
///     0 = Url(String url, Option<PageContext> context)
///     1 = Text(String text)
///     2 = Image(...) — externally managed, not decoded
///     3 = Zip(String url, String path)
///   thumbnail: Option<String>
///   has_description: bool
///   description: Option<String>
///
/// The page index is the position in the Vec (0-based), not a serialized field.
List<Page> decodePageList(PostcardReader r) {
  final List<({String? base64, String? text, String? url})> pages = r.readList(() {
    // PageContent enum variant
    final int variant = r.readVarInt();
    String? url;
    String? base64;
    String? text;
    switch (variant) {
      case 0: // Url(String, Option<PageContext>)
        url = r.readString();
        // Option<PageContext> — skip (read as None/Some + fields if present)
        _skipPageContext(r);
      case 1: // Text(String)
        text = r.readString();
      case 2: // Image — externally managed, no serialized data expected
        break;
      case 3: // Zip(String url, String path)
        url = r.readString();
        r.readString(); // path (discard)
    }
    // thumbnail: Option<String>
    r.readOption(r.readString);
    // has_description: bool
    r.readBool();
    // description: Option<String>
    r.readOption(r.readString);
    return (url: url, base64: base64, text: text);
  });
  return <Page>[
    for (int i = 0; i < pages.length; i++)
      Page(index: i, url: pages[i].url, base64: pages[i].base64, text: pages[i].text),
  ];
}

/// Skip an Option<PageContext> field in the postcard stream.
/// PageContext is HashMap<String, String> in Rust — serialized as varint(len) + pairs.
/// We don't use it, so just advance past it.
void _skipPageContext(PostcardReader r) {
  final int tag = r.readU8();
  if (tag == 0) return; // None
  // Some(HashMap<String, String>) — varint length + key-value pairs
  final int len = r.readVarInt();
  for (var i = 0; i < len; i++) {
    r.readString(); // key
    r.readString(); // value
  }
}

// ---------------------------------------------------------------------------
// Viewer / UpdateStrategy enums
// ---------------------------------------------------------------------------

/// Matches Rust `Viewer` enum in aidoku-rs (serde index order).
enum AidokuViewer { unknown, ltr, rtl, vertical, webtoon }

/// Matches Rust `UpdateStrategy` enum in aidoku-rs (serde index order).
enum AidokuUpdateStrategy { always, never }

/// Read a varint discriminant and return the corresponding enum value.
/// Out-of-range discriminants return the first value (index 0).
T decodeEnum<T>(PostcardReader r, List<T> values) {
  final int idx = r.readVarInt();
  if (idx < 0 || idx >= values.length) return values[0];
  return values[idx];
}

// ---------------------------------------------------------------------------
// HomeLayout model classes
// ---------------------------------------------------------------------------
