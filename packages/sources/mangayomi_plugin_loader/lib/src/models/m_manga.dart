/// Publishing status matching Mangayomi's `Status` enum.
enum MStatus {
  ongoing,
  completed,
  canceled,
  unknown,
  onHiatus,
  publishingFinished;

  /// Parses Mangayomi's JS integer codes (`0..4`) or enum names.
  static MStatus fromRaw(Object? raw) {
    if (raw is MStatus) return raw;
    if (raw is num) {
      return switch (raw.toInt()) {
        0 => ongoing,
        1 => completed,
        2 => onHiatus,
        3 => canceled,
        4 => publishingFinished,
        _ => unknown,
      };
    }
    if (raw is String) {
      final String s = raw.trim().toLowerCase();
      final int? n = int.tryParse(s);
      if (n != null) return fromRaw(n);
      for (final MStatus status in values) {
        if (status.name.toLowerCase() == s) return status;
      }
      if (s.contains('ongoing') || s.contains('publishing')) return ongoing;
      if (s.contains('complete') || s.contains('finish')) return completed;
      if (s.contains('hiatus')) return onHiatus;
      if (s.contains('cancel') || s.contains('drop')) return canceled;
    }
    return unknown;
  }
}

/// Mangayomi manga / anime / novel item returned by `getPopular`,
/// `getLatestUpdates`, `search`, and `getDetail`.
final class MManga {
  MManga({
    this.author,
    this.artist,
    this.genre,
    this.imageUrl,
    this.link,
    this.name,
    this.status = MStatus.unknown,
    this.description,
    this.chapters,
  });

  factory MManga.fromJson(Map<String, Object?> json) {
    final Object? rawChapters = json['chapters'] ?? json['episodes'];
    return MManga(
      name: json['name']?.toString(),
      link: json['link']?.toString(),
      imageUrl: json['imageUrl']?.toString(),
      description: json['description']?.toString(),
      author: json['author']?.toString(),
      artist: json['artist']?.toString(),
      status: MStatus.fromRaw(json['status']),
      genre: (json['genre'] as List<Object?>?)?.map((Object? e) => '$e').toList() ?? <String>[],
      chapters: rawChapters is List<Object?>
          ? <MChapter>[
              for (final Object? item in rawChapters)
                if (item is Map<Object?, Object?>) MChapter.fromJson(Map<String, Object?>.from(item)),
            ]
          : <MChapter>[],
    );
  }

  String? name;
  String? link;
  String? imageUrl;
  String? description;
  String? author;
  String? artist;
  MStatus? status;
  List<String>? genre;
  List<MChapter>? chapters;

  Map<String, Object?> toJson() => <String, Object?>{
    'name': name,
    'link': link,
    'imageUrl': imageUrl,
    'description': description,
    'author': author,
    'artist': artist,
    'status': (status ?? MStatus.unknown).name,
    'genre': genre ?? const <String>[],
    'chapters': <Map<String, Object?>>[for (final MChapter c in chapters ?? const <MChapter>[]) c.toJson()],
  };
}

/// Mangayomi chapter or episode returned inside [MManga.chapters].
final class MChapter {
  MChapter({this.name, this.url, this.dateUpload, this.scanlator});

  factory MChapter.fromJson(Map<String, Object?> json) => MChapter(
    name: json['name']?.toString(),
    url: json['url']?.toString(),
    dateUpload: json['dateUpload']?.toString(),
    scanlator: json['scanlator']?.toString(),
  );

  String? name;
  String? url;
  String? dateUpload;
  String? scanlator;

  Map<String, Object?> toJson() => <String, Object?>{
    'name': name,
    'url': url,
    'dateUpload': dateUpload,
    'scanlator': scanlator,
  };
}

/// Paginated list of [MManga] returned by Mangayomi search and browse calls.
final class MPages {
  MPages(this.list, [this.hasNextPage = false]);

  factory MPages.fromJson(Map<String, Object?> json) => MPages(
    <MManga>[
      for (final Object? item in json['list'] as List<Object?>? ?? const <Object?>[])
        if (item is Map<Object?, Object?>) MManga.fromJson(Map<String, Object?>.from(item)),
    ],
    json['hasNextPage'] == true,
  );

  List<MManga> list;
  bool hasNextPage;

  Map<String, Object?> toJson() => <String, Object?>{
    'list': <Map<String, Object?>>[for (final MManga m in list) m.toJson()],
    'hasNextPage': hasNextPage,
  };
}

/// One manga page URL and optional per-page HTTP headers.
final class MPageUrl {
  MPageUrl(this.url, {this.fileName, this.headers});

  factory MPageUrl.fromRaw(Object? raw) {
    if (raw is String) return MPageUrl(raw.trim());
    if (raw is Map<Object?, Object?>) {
      final map = Map<String, Object?>.from(raw);
      return MPageUrl(
        (map['url'] ?? '').toString().trim(),
        fileName: map['fileName']?.toString(),
        headers: _stringMap(map['headers']),
      );
    }
    return MPageUrl('');
  }

  String url;
  String? fileName;
  Map<String, String>? headers;

  Map<String, Object?> toJson() => <String, Object?>{
    'url': url,
    if (headers != null) 'headers': headers,
    if (fileName != null) 'fileName': fileName,
  };
}

/// Subtitle or audio track attached to an [MVideo].
final class MTrack {
  MTrack({this.file, this.label});

  factory MTrack.fromJson(Map<String, Object?> json) => MTrack(
    file: json['file']?.toString().trim(),
    label: json['label']?.toString().trim(),
  );

  String? file;
  String? label;

  Map<String, Object?> toJson() => <String, Object?>{'file': file, 'label': label};
}

/// Playable video stream returned by Mangayomi anime extensions (`getVideoList`)
/// and host video extractors.
final class MVideo {
  MVideo(
    this.url,
    this.quality,
    this.originalUrl, {
    this.headers,
    this.subtitles,
    this.audios,
  });

  factory MVideo.fromJson(Map<String, Object?> json) => MVideo(
    (json['url'] ?? '').toString().trim(),
    (json['quality'] ?? '').toString().trim(),
    (json['originalUrl'] ?? json['url'] ?? '').toString().trim(),
    headers: _stringMap(json['headers']),
    subtitles: <MTrack>[
      for (final Object? item in json['subtitles'] as List<Object?>? ?? const <Object?>[])
        if (item is Map<Object?, Object?>) MTrack.fromJson(Map<String, Object?>.from(item)),
    ],
    audios: <MTrack>[
      for (final Object? item in json['audios'] as List<Object?>? ?? const <Object?>[])
        if (item is Map<Object?, Object?>) MTrack.fromJson(Map<String, Object?>.from(item)),
    ],
  );

  String url;
  String quality;
  String originalUrl;
  Map<String, String>? headers;
  List<MTrack>? subtitles;
  List<MTrack>? audios;

  Map<String, Object?> toJson() => <String, Object?>{
    'url': url,
    'quality': quality,
    'originalUrl': originalUrl,
    'headers': headers,
    'subtitles': <Map<String, Object?>>[for (final MTrack t in subtitles ?? const <MTrack>[]) t.toJson()],
    'audios': <Map<String, Object?>>[for (final MTrack t in audios ?? const <MTrack>[]) t.toJson()],
  };
}

Map<String, String>? _stringMap(Object? raw) {
  if (raw is! Map<Object?, Object?>) return null;
  return <String, String>{
    for (final MapEntry<Object?, Object?> e in raw.entries)
      if (e.key != null && e.value != null) '${e.key}': '${e.value}',
  };
}
