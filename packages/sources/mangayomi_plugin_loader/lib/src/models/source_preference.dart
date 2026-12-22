/// Mangayomi source preference descriptors returned by `getSourcePreferences()`.
final class SourcePreference {
  SourcePreference({
    this.id,
    this.sourceId,
    this.key,
    this.checkBoxPreference,
    this.switchPreferenceCompat,
    this.listPreference,
    this.multiSelectListPreference,
    this.editTextPreference,
  });

  factory SourcePreference.fromJson(Map<String, Object?> json) => SourcePreference(
    id: (json['id'] as num?)?.toInt(),
    sourceId: (json['sourceId'] as num?)?.toInt(),
    key: json['key']?.toString(),
    checkBoxPreference: _mapOrNull(json['checkBoxPreference'], CheckBoxPreference.fromJson),
    switchPreferenceCompat: _mapOrNull(json['switchPreferenceCompat'], SwitchPreferenceCompat.fromJson),
    listPreference: _mapOrNull(json['listPreference'], ListPreference.fromJson),
    multiSelectListPreference: _mapOrNull(json['multiSelectListPreference'], MultiSelectListPreference.fromJson),
    editTextPreference: _mapOrNull(json['editTextPreference'], EditTextPreference.fromJson),
  );

  int? id;
  int? sourceId;
  String? key;
  CheckBoxPreference? checkBoxPreference;
  SwitchPreferenceCompat? switchPreferenceCompat;
  ListPreference? listPreference;
  MultiSelectListPreference? multiSelectListPreference;
  EditTextPreference? editTextPreference;

  /// Effective default value for `SharedPreferences.get(key)` /
  /// `getPreferenceValue(sourceId, key)`.
  Object? get defaultValue {
    if (checkBoxPreference != null) return checkBoxPreference!.value ?? false;
    if (switchPreferenceCompat != null) return switchPreferenceCompat!.value ?? false;
    if (listPreference != null) {
      final ListPreference lp = listPreference!;
      final List<String> vals = lp.entryValues ?? const <String>[];
      final int idx = lp.valueIndex ?? 0;
      return idx >= 0 && idx < vals.length ? vals[idx] : '';
    }
    if (multiSelectListPreference != null) {
      return multiSelectListPreference!.values ?? const <String>[];
    }
    if (editTextPreference != null) return editTextPreference!.value ?? editTextPreference!.text ?? '';
    return null;
  }

  Map<String, Object?> toJson() => <String, Object?>{
    if (id != null) 'id': id,
    if (sourceId != null) 'sourceId': sourceId,
    'key': key,
    if (checkBoxPreference != null) 'checkBoxPreference': checkBoxPreference!.toJson(),
    if (switchPreferenceCompat != null) 'switchPreferenceCompat': switchPreferenceCompat!.toJson(),
    if (listPreference != null) 'listPreference': listPreference!.toJson(),
    if (multiSelectListPreference != null) 'multiSelectListPreference': multiSelectListPreference!.toJson(),
    if (editTextPreference != null) 'editTextPreference': editTextPreference!.toJson(),
  };
}

final class CheckBoxPreference {
  CheckBoxPreference({this.key, this.title, this.summary, this.value});

  factory CheckBoxPreference.fromJson(Map<String, Object?> json) => CheckBoxPreference(
    key: json['key']?.toString(),
    title: json['title']?.toString(),
    summary: json['summary']?.toString(),
    value: json['value'] as bool?,
  );

  String? key;
  String? title;
  String? summary;
  bool? value;

  Map<String, Object?> toJson() => <String, Object?>{'title': title, 'summary': summary, 'value': value};
}

final class SwitchPreferenceCompat {
  SwitchPreferenceCompat({this.key, this.title, this.summary, this.value});

  factory SwitchPreferenceCompat.fromJson(Map<String, Object?> json) => SwitchPreferenceCompat(
    key: json['key']?.toString(),
    title: json['title']?.toString(),
    summary: json['summary']?.toString(),
    value: json['value'] as bool?,
  );

  String? key;
  String? title;
  String? summary;
  bool? value;

  Map<String, Object?> toJson() => <String, Object?>{'title': title, 'summary': summary, 'value': value};
}

final class ListPreference {
  ListPreference({this.key, this.title, this.summary, this.valueIndex, this.entries, this.entryValues});

  factory ListPreference.fromJson(Map<String, Object?> json) => ListPreference(
    key: json['key']?.toString(),
    title: json['title']?.toString(),
    summary: json['summary']?.toString(),
    valueIndex: (json['valueIndex'] as num?)?.toInt(),
    entries: _stringsOrNull(json['entries']),
    entryValues: _stringsOrNull(json['entryValues']),
  );

  String? key;
  String? title;
  String? summary;
  int? valueIndex;
  List<String>? entries;
  List<String>? entryValues;

  Map<String, Object?> toJson() => <String, Object?>{
    'title': title,
    'summary': summary,
    'valueIndex': valueIndex,
    'entries': entries,
    'entryValues': entryValues,
  };
}

final class MultiSelectListPreference {
  MultiSelectListPreference({this.key, this.title, this.summary, this.entries, this.entryValues, this.values});

  factory MultiSelectListPreference.fromJson(Map<String, Object?> json) => MultiSelectListPreference(
    key: json['key']?.toString(),
    title: json['title']?.toString(),
    summary: json['summary']?.toString(),
    entries: _stringsOrNull(json['entries']),
    entryValues: _stringsOrNull(json['entryValues']),
    values: _stringsOrNull(json['values']),
  );

  String? key;
  String? title;
  String? summary;
  List<String>? entries;
  List<String>? entryValues;
  List<String>? values;

  Map<String, Object?> toJson() => <String, Object?>{
    'title': title,
    'summary': summary,
    'entries': entries,
    'entryValues': entryValues,
    'values': values,
  };
}

final class EditTextPreference {
  EditTextPreference({
    this.key,
    this.title,
    this.summary,
    this.value,
    this.dialogTitle,
    this.dialogMessage,
    this.text,
  });

  factory EditTextPreference.fromJson(Map<String, Object?> json) => EditTextPreference(
    key: json['key']?.toString(),
    title: json['title']?.toString(),
    summary: json['summary']?.toString(),
    value: json['value']?.toString(),
    dialogTitle: json['dialogTitle']?.toString(),
    dialogMessage: json['dialogMessage']?.toString(),
    text: json['text']?.toString(),
  );

  String? key;
  String? title;
  String? summary;
  String? value;
  String? dialogTitle;
  String? dialogMessage;
  String? text;

  Map<String, Object?> toJson() => <String, Object?>{
    'title': title,
    'summary': summary,
    'value': value,
    'dialogTitle': dialogTitle,
    'dialogMessage': dialogMessage,
    'text': text,
  };
}

T? _mapOrNull<T>(Object? raw, T Function(Map<String, Object?>) decode) =>
    raw is Map<Object?, Object?> ? decode(Map<String, Object?>.from(raw)) : null;

List<String>? _stringsOrNull(Object? raw) => raw is List<Object?> ? <String>[for (final Object? e in raw) '$e'] : null;
