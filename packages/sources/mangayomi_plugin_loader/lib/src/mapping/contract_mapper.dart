import 'package:mangayomi_plugin_loader/src/models/m_filter.dart';
import 'package:mangayomi_plugin_loader/src/models/m_manga.dart';
import 'package:source_runtime/source_contracts.dart';

/// Maps Mangayomi domain models (`MPages`, `MManga`, `MChapter`, `MPageUrl`,
/// `MFilterList`) to and from backend-neutral `source_runtime` contracts.
abstract final class MangayomiContractMapper {
  /// Maps Mangayomi [MPages] to a contract [SearchPage].
  static SearchPage toSearchPage({
    required MPages pages,
    required SourceIdentity identity,
    required String settingsRevision,
    required int page,
    List<String> warnings = const <String>[],
  }) {
    final hits = <SearchHit>[
      for (final MManga item in pages.list)
        if ((item.link ?? '').trim().isNotEmpty || (item.name ?? '').trim().isNotEmpty)
          SearchHit(
            ref: NativeMangaRef(
              source: identity,
              mangaId: (item.link ?? item.name ?? '').trim(),
              settingsRevision: settingsRevision,
              context: <String, Object?>{
                if (item.link != null) 'link': item.link,
                if (item.name != null) 'name': item.name,
                if (item.imageUrl != null) 'imageUrl': item.imageUrl,
              },
            ),
            title: (item.name ?? item.link ?? '').trim(),
            coverUrl: _nonEmpty(item.imageUrl),
            authors: splitNames(item.author),
          ),
    ];
    return SearchPage(
      hits: hits,
      nextCursor: pages.hasNextPage && hits.isNotEmpty ? '${page + 1}' : null,
      warnings: warnings,
    );
  }

  /// Maps Mangayomi [MManga] (with fallback fields from `ref.context`) to a
  /// contract [MangaSnapshot].
  static MangaSnapshot toMangaSnapshot({
    required NativeMangaRef ref,
    required MManga detail,
    required ContentRatingLevel sourceRating,
    String? baseUrl,
  }) {
    final String fallbackTitle = (ref.context['name'] as String?) ?? ref.mangaId;
    final String title = _nonEmpty(detail.name) ?? fallbackTitle;
    final String? coverUrl = _nonEmpty(detail.imageUrl) ?? _nonEmpty(ref.context['imageUrl'] as String?);
    final String? link = _nonEmpty(detail.link) ?? _nonEmpty(ref.context['link'] as String?) ?? _nonEmpty(ref.mangaId);
    final String? resolvedUrl = _resolveUrl(baseUrl, link);

    final List<MChapter> rawChapters = detail.chapters ?? const <MChapter>[];
    final chapters = <NativeChapter>[
      for (var i = 0; i < rawChapters.length; i++) _toNativeChapter(rawChapters[i], i, baseUrl),
    ];

    return MangaSnapshot(
      ref: ref.withHandle(null),
      metadata: MangaMetadata(
        title: title,
        authors: splitNames(detail.author),
        artists: splitNames(detail.artist),
        description: _nonEmpty(detail.description),
        tags: <String>[
          for (final String tag in detail.genre ?? const <String>[])
            if (tag.trim().isNotEmpty) tag.trim(),
        ],
        status: toPublishingStatus(detail.status),
        contentRating: sourceRating,
        url: resolvedUrl,
        coverUrl: coverUrl,
      ),
      chapters: chapters,
    );
  }

  /// Maps Mangayomi `getPageList` results + source default [sourceHeaders] to
  /// a [ChapterPageList]. Per-page headers override [sourceHeaders].
  static ChapterPageList toChapterPageList(
    List<MPageUrl> pages, {
    Map<String, String> sourceHeaders = const <String, String>{},
    List<String> warnings = const <String>[],
  }) => ChapterPageList(
    pages: <ChapterPage>[
      for (var i = 0; i < pages.length; i++)
        ChapterPage(
          index: i,
          imageUrl: _nonEmpty(pages[i].url),
          headers: <String, String>{...sourceHeaders, ...?pages[i].headers},
        ),
    ],
    warnings: warnings,
  );

  static PublishingStatus toPublishingStatus(MStatus? status) => switch (status) {
    MStatus.ongoing => PublishingStatus.ongoing,
    MStatus.completed || MStatus.publishingFinished => PublishingStatus.completed,
    MStatus.onHiatus => PublishingStatus.hiatus,
    MStatus.canceled => PublishingStatus.cancelled,
    MStatus.unknown || null => PublishingStatus.unknown,
  };

  /// Maps Mangayomi filter models to backend-neutral [SourceFilterDescriptor]s.
  static List<SourceFilterDescriptor> toFilterDescriptors(List<Object?> filters) {
    final out = <SourceFilterDescriptor>[];
    for (var i = 0; i < filters.length; i++) {
      final SourceFilterDescriptor? mapped = _mapFilter('$i', filters[i]);
      if (mapped != null) out.add(mapped);
    }
    return out;
  }

  /// Applies contract [FilterValue] selections onto a fresh Mangayomi filter
  /// list (matching the exact IDs emitted by [toFilterDescriptors]).
  static List<Object?> applyFilterValues(List<Object?> baseFilters, List<FilterValue> selections) {
    if (selections.isEmpty) return baseFilters;
    final byId = <String, Object?>{for (final FilterValue f in selections) f.id: f.value};
    for (var i = 0; i < baseFilters.length; i++) {
      _applyFilter('$i', baseFilters[i], byId);
    }
    return baseFilters;
  }

  static SourceFilterDescriptor? _mapFilter(String id, Object? filter) {
    if (filter is HeaderFilter || filter is SeparatorFilter) return null;
    if (filter is TextFilter) {
      return SourceFilterDescriptor(id: id, title: filter.name, kind: SourceFilterKind.text);
    }
    if (filter is CheckBoxFilter) {
      return SourceFilterDescriptor(id: id, title: filter.name, kind: SourceFilterKind.toggle);
    }
    if (filter is TriStateFilter) {
      return SourceFilterDescriptor(
        id: id,
        title: filter.name,
        kind: SourceFilterKind.toggle,
        supportsExclude: true,
      );
    }
    if (filter is SelectFilter) {
      return SourceFilterDescriptor(
        id: id,
        title: filter.name,
        kind: SourceFilterKind.select,
        options: <SourceFilterOption>[
          for (var i = 0; i < filter.values.length; i++)
            SourceFilterOption(id: '$i', label: _optionLabel(filter.values[i], i)),
        ],
      );
    }
    if (filter is SortFilter) {
      return SourceFilterDescriptor(
        id: id,
        title: filter.name,
        kind: SourceFilterKind.sort,
        options: <SourceFilterOption>[
          for (var i = 0; i < filter.values.length; i++)
            SourceFilterOption(id: '$i', label: _optionLabel(filter.values[i], i)),
        ],
      );
    }
    if (filter is GroupFilter) {
      return SourceFilterDescriptor(
        id: id,
        title: filter.name,
        kind: SourceFilterKind.group,
        children: <SourceFilterDescriptor>[
          for (var i = 0; i < filter.state.length; i++)
            if (_mapFilter('$id.$i', filter.state[i]) case final SourceFilterDescriptor child) child,
        ],
      );
    }
    return null;
  }

  static void _applyFilter(String id, Object? filter, Map<String, Object?> byId) {
    final Object? raw = byId[id];
    if (filter is TextFilter) {
      if (raw != null) filter.state = raw.toString();
    } else if (filter is CheckBoxFilter) {
      if (raw is bool) {
        filter.state = raw;
      } else if (raw is String) {
        final String lower = raw.toLowerCase();
        filter.state = lower == 'true' || lower == 'include' || lower == 'included' || lower == '1';
      }
    } else if (filter is TriStateFilter) {
      if (raw is num) {
        filter.state = raw.toInt().clamp(0, 2);
      } else if (raw is bool) {
        filter.state = raw ? 1 : 0;
      } else if (raw is String) {
        filter.state = switch (raw.toLowerCase()) {
          'include' || 'included' || 'true' || '1' => 1,
          'exclude' || 'excluded' || '2' => 2,
          _ => 0,
        };
      }
    } else if (filter is SelectFilter && filter.values.isNotEmpty) {
      final int? idx = _resolveOptionIndex(raw, filter.values);
      if (idx != null) filter.state = idx.clamp(0, filter.values.length - 1);
    } else if (filter is SortFilter && filter.values.isNotEmpty) {
      if (raw is Map<Object?, Object?>) {
        final int? idx = _resolveOptionIndex(raw['index'] ?? raw['id'], filter.values);
        final asc = raw['ascending'] == true;
        if (idx != null) filter.state = SortState(idx.clamp(0, filter.values.length - 1), asc);
      } else {
        final int? idx = _resolveOptionIndex(raw, filter.values);
        if (idx != null) filter.state = SortState(idx.clamp(0, filter.values.length - 1), false);
      }
    } else if (filter is GroupFilter) {
      final merged = Map<String, Object?>.of(byId);
      if (raw is List<Object?>) {
        for (final Object? entry in raw) {
          if (entry is Map<Object?, Object?> && entry['id'] is String) {
            merged[entry['id']! as String] = entry['value'];
          }
        }
      }
      for (var i = 0; i < filter.state.length; i++) {
        _applyFilter('$id.$i', filter.state[i], merged);
      }
    }
  }

  static String _optionLabel(Object? option, int index) {
    if (option is SelectFilterOption) return option.name;
    return option?.toString() ?? '$index';
  }

  static int? _resolveOptionIndex(Object? raw, List<Object?> values) {
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    if (raw is String) {
      final int? numeric = int.tryParse(raw);
      if (numeric != null) return numeric;
      for (var i = 0; i < values.length; i++) {
        final Object? opt = values[i];
        if (opt is SelectFilterOption && (opt.value == raw || opt.name == raw)) return i;
        if (opt?.toString() == raw) return i;
      }
    }
    return null;
  }

  static NativeChapter _toNativeChapter(MChapter ch, int index, String? baseUrl) {
    final String url = (ch.url ?? '').trim();
    final String name = (ch.name ?? '').trim();
    return NativeChapter(
      chapterId: url.isNotEmpty ? url : (name.isNotEmpty ? name : 'ch-$index'),
      sourceOrder: index,
      title: name.isEmpty ? null : name,
      chapterNumber: _parseChapterNumber(name),
      scanlators: splitNames(ch.scanlator),
      dateUploaded: _parseUploadedDate(ch.dateUpload),
      url: _resolveUrl(baseUrl, url.isEmpty ? null : url),
      context: <String, Object?>{
        if (ch.url != null) 'url': ch.url,
        if (ch.name != null) 'name': ch.name,
        if (ch.dateUpload != null) 'dateUpload': ch.dateUpload,
        if (ch.scanlator != null) 'scanlator': ch.scanlator,
      },
    );
  }

  static DateTime? _parseUploadedDate(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final String trimmed = raw.trim();
    final int? numeric = int.tryParse(trimmed);
    if (numeric != null) {
      final int ms = numeric.abs() < 100000000000 ? numeric * 1000 : numeric;
      return DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
    }
    return DateTime.tryParse(trimmed)?.toUtc();
  }

  static double? _parseChapterNumber(String name) {
    if (name.isEmpty) return null;
    final RegExpMatch? match =
        RegExp(r'(?:ch(?:apter|\.)?|ep(?:isode|\.)?|#)\s*(\d+(?:\.\d+)?)', caseSensitive: false).firstMatch(name) ??
        RegExp(r'\b(\d+(?:\.\d+)?)\b').firstMatch(name);
    return match == null ? null : double.tryParse(match.group(1)!);
  }

  static List<String> splitNames(String? raw) {
    if (raw == null || raw.trim().isEmpty) return const <String>[];
    return raw.split(RegExp('[,;/]')).map((String s) => s.trim()).where((String s) => s.isNotEmpty).toList();
  }

  static String? _nonEmpty(String? value) {
    if (value == null) return null;
    final String trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  static String? _resolveUrl(String? baseUrl, String? pathOrUrl) {
    if (pathOrUrl == null || pathOrUrl.isEmpty) return null;
    final Uri? parsed = Uri.tryParse(pathOrUrl);
    if (parsed != null && parsed.hasScheme) return pathOrUrl;
    if (baseUrl != null && baseUrl.isNotEmpty) {
      final Uri? base = Uri.tryParse(baseUrl);
      if (base != null && base.hasScheme) return base.resolve(pathOrUrl).toString();
    }
    return pathOrUrl;
  }
}
