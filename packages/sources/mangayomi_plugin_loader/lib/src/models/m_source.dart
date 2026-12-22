/// Source descriptor passed to Mangayomi JS (`this.source`) and Dart
/// (`main(MSource source)`) extensions.
final class MSource {
  MSource({
    this.id,
    this.name,
    this.baseUrl,
    this.lang,
    this.isFullData,
    this.hasCloudflare,
    this.dateFormat,
    this.dateFormatLocale,
    this.apiUrl,
    this.additionalParams,
    this.headers,
  });

  factory MSource.fromJson(Map<String, Object?> json) => MSource(
    id: (json['id'] as num?)?.toInt(),
    name: json['name'] as String?,
    baseUrl: json['baseUrl'] as String?,
    lang: json['lang'] as String?,
    isFullData: json['isFullData'] as bool?,
    hasCloudflare: json['hasCloudflare'] as bool?,
    dateFormat: json['dateFormat'] as String?,
    dateFormatLocale: json['dateFormatLocale'] as String?,
    apiUrl: json['apiUrl'] as String?,
    additionalParams: json['additionalParams'] as String?,
    headers: json['headers'] as String?,
  );

  int? id;
  String? name;
  String? baseUrl;
  String? lang;
  bool? isFullData;
  bool? hasCloudflare;
  String? dateFormat;
  String? dateFormatLocale;
  String? apiUrl;
  String? additionalParams;
  String? headers;

  Map<String, Object?> toJson() => <String, Object?>{
    'apiUrl': apiUrl,
    'baseUrl': baseUrl,
    'dateFormat': dateFormat,
    'dateFormatLocale': dateFormatLocale,
    'hasCloudflare': hasCloudflare,
    'id': id,
    'isFullData': isFullData,
    'lang': lang,
    'name': name,
    'additionalParams': additionalParams,
    if (headers != null) 'headers': headers,
  };
}
