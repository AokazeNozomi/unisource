/// Mangayomi filter model hierarchy shared by JS and Dart extensions.
final class MFilterList {
  MFilterList(this.filters);

  factory MFilterList.fromJson(Map<String, Object?> json) =>
      MFilterList(fromJsonFilterValuesToList(json['filters'] as List<Object?>? ?? const <Object?>[]));

  List<Object?> filters;

  Map<String, Object?> toJson() => <String, Object?>{'filters': filterValuesListToJson(filters)};
}

final class SelectFilter {
  SelectFilter(this.type, this.name, this.state, this.values, [this.typeName = 'SelectFilter']);

  factory SelectFilter.fromJson(Map<String, Object?> json) => SelectFilter(
    (json['type'] ?? json['key'])?.toString(),
    (json['name'] ?? '').toString(),
    (json['state'] as num?)?.toInt() ?? 0,
    fromJsonFilterValuesToList(json['values'] as List<Object?>? ?? const <Object?>[]),
    json['type_name']?.toString() ?? 'SelectFilter',
  );

  String? type;
  String name;
  int state;
  List<Object?> values;
  String? typeName;

  Map<String, Object?> toJson() => <String, Object?>{
    'type': type,
    if (type != null) 'key': type,
    'name': name,
    'state': state,
    'values': filterValuesListToJson(values),
    'type_name': 'SelectFilter',
  };
}

final class SelectFilterOption {
  SelectFilterOption(this.name, this.value, [this.typeName = 'SelectOption']);

  factory SelectFilterOption.fromJson(Map<String, Object?> json) => SelectFilterOption(
    (json['name'] ?? '').toString(),
    (json['value'] ?? '').toString(),
    json['type_name']?.toString() ?? 'SelectOption',
  );

  String name;
  String value;
  String? typeName;

  Map<String, Object?> toJson() => <String, Object?>{'value': value, 'name': name, 'type_name': 'SelectOption'};
}

final class SeparatorFilter {
  SeparatorFilter([this.typeName = 'SeparatorFilter', this.type = '']);

  factory SeparatorFilter.fromJson(Map<String, Object?> json) =>
      SeparatorFilter(json['type_name']?.toString() ?? 'SeparatorFilter', json['type']?.toString() ?? '');

  String? type;
  String? typeName;

  Map<String, Object?> toJson() => <String, Object?>{'type': type, 'type_name': 'SeparatorFilter'};
}

final class HeaderFilter {
  HeaderFilter(this.name, [this.typeName = 'HeaderFilter', this.type = '']);

  factory HeaderFilter.fromJson(Map<String, Object?> json) => HeaderFilter(
    (json['name'] ?? '').toString(),
    json['type_name']?.toString() ?? 'HeaderFilter',
    (json['value'] ?? json['type'])?.toString() ?? '',
  );

  String? type;
  String name;
  String? typeName;

  Map<String, Object?> toJson() => <String, Object?>{'type': type, 'name': name, 'type_name': 'HeaderFilter'};
}

final class TextFilter {
  TextFilter(this.type, this.name, [this.typeName = 'TextFilter', this.state = '']);

  factory TextFilter.fromJson(Map<String, Object?> json) => TextFilter(
    (json['type'] ?? json['key'])?.toString(),
    (json['name'] ?? '').toString(),
    json['type_name']?.toString() ?? 'TextFilter',
    (json['state'] ?? '').toString(),
  );

  String? type;
  String name;
  String state;
  String? typeName;

  Map<String, Object?> toJson() => <String, Object?>{
    'type': type,
    if (type != null) 'key': type,
    'name': name,
    'state': state,
    'type_name': 'TextFilter',
  };
}

final class SortState {
  SortState(this.index, this.ascending, [this.typeName = 'SortState']);

  factory SortState.fromJson(Map<String, Object?> json) => SortState(
    (json['index'] as num?)?.toInt() ?? 0,
    json['ascending'] == true,
    json['type_name']?.toString() ?? 'SortState',
  );

  int index;
  bool ascending;
  String? typeName;

  Map<String, Object?> toJson() => <String, Object?>{'index': index, 'ascending': ascending, 'type_name': 'SortState'};
}

final class SortFilter {
  SortFilter(this.type, this.name, this.state, this.values, [this.typeName = 'SortFilter']);

  factory SortFilter.fromJson(Map<String, Object?> json) => SortFilter(
    (json['type'] ?? json['key'])?.toString(),
    (json['name'] ?? '').toString(),
    json['state'] is Map<Object?, Object?>
        ? SortState.fromJson(Map<String, Object?>.from(json['state']! as Map<Object?, Object?>))
        : SortState(0, false),
    fromJsonFilterValuesToList(json['values'] as List<Object?>? ?? const <Object?>[]),
    json['type_name']?.toString() ?? 'SortFilter',
  );

  String? type;
  String name;
  SortState state;
  List<Object?> values;
  String? typeName;

  Map<String, Object?> toJson() => <String, Object?>{
    'type': type,
    if (type != null) 'key': type,
    'name': name,
    'state': state.toJson(),
    'values': filterValuesListToJson(values),
    'type_name': 'SortFilter',
  };
}

final class TriStateFilter {
  TriStateFilter(this.type, this.name, this.value, [this.typeName = 'TriState', this.state = 0]);

  factory TriStateFilter.fromJson(Map<String, Object?> json) => TriStateFilter(
    (json['type'] ?? json['key'])?.toString(),
    (json['name'] ?? '').toString(),
    (json['value'] ?? '').toString(),
    json['type_name']?.toString() ?? 'TriState',
    (json['state'] as num?)?.toInt() ?? 0,
  );

  String? type;
  String name;
  String value;
  int state;
  String? typeName;

  Map<String, Object?> toJson() => <String, Object?>{
    'type': type,
    if (type != null) 'key': type,
    'name': name,
    'value': value,
    'state': state,
    'type_name': 'TriState',
  };
}

final class GroupFilter {
  GroupFilter(this.type, this.name, this.state, [this.typeName = 'GroupFilter']);

  factory GroupFilter.fromJson(Map<String, Object?> json) => GroupFilter(
    (json['type'] ?? json['key'])?.toString(),
    (json['name'] ?? '').toString(),
    fromJsonFilterValuesToList(json['state'] as List<Object?>? ?? const <Object?>[]),
    json['type_name']?.toString() ?? 'GroupFilter',
  );

  String? type;
  String name;
  List<Object?> state;
  String? typeName;

  Map<String, Object?> toJson() => <String, Object?>{
    'type': type,
    if (type != null) 'key': type,
    'name': name,
    'state': filterValuesListToJson(state),
    'type_name': 'GroupFilter',
  };
}

final class CheckBoxFilter {
  CheckBoxFilter(this.type, this.name, this.value, [this.typeName = 'CheckBox', this.state = false]);

  factory CheckBoxFilter.fromJson(Map<String, Object?> json) => CheckBoxFilter(
    (json['type'] ?? json['key'])?.toString(),
    (json['name'] ?? '').toString(),
    (json['value'] ?? '').toString(),
    json['type_name']?.toString() ?? 'CheckBox',
    json['state'] == true,
  );

  String? type;
  String name;
  String value;
  bool state;
  String? typeName;

  Map<String, Object?> toJson() => <String, Object?>{
    'type': type,
    if (type != null) 'key': type,
    'name': name,
    'value': value,
    'state': state,
    'type_name': 'CheckBox',
  };
}

/// Decodes a Mangayomi JSON filter array into typed filter objects.
///
/// Unknown `type_name` entries are skipped (with optional [onWarning]) rather
/// than failing the entire filter list so future upstream filter kinds do not
/// break older hosts.
List<Object?> fromJsonFilterValuesToList(List<Object?> list, {void Function(String warning)? onWarning}) {
  final out = <Object?>[];
  for (final item in list) {
    if (item is! Map<Object?, Object?>) continue;
    final map = Map<String, Object?>.from(item);
    final typeName = map['type_name']?.toString();
    final Object? decoded = switch (typeName) {
      'TriState' => TriStateFilter.fromJson(map),
      'CheckBox' => CheckBoxFilter.fromJson(map),
      'SelectOption' => SelectFilterOption.fromJson(map),
      'SelectFilter' => SelectFilter.fromJson(map),
      'SeparatorFilter' => SeparatorFilter.fromJson(map),
      'HeaderFilter' => HeaderFilter.fromJson(map),
      'TextFilter' => TextFilter.fromJson(map),
      'SortFilter' => SortFilter.fromJson(map),
      'GroupFilter' => GroupFilter.fromJson(map),
      _ => null,
    };
    if (decoded != null) {
      out.add(decoded);
    } else {
      onWarning?.call('Skipping unknown Mangayomi filter type_name "$typeName"');
    }
  }
  return out;
}

/// Serializes Mangayomi filter objects back into their JSON wire shape.
List<Map<String, Object?>> filterValuesListToJson(List<Object?> list) => <Map<String, Object?>>[
  for (final Object? item in list)
    if (item is SelectFilter)
      item.toJson()
    else if (item is SelectFilterOption)
      item.toJson()
    else if (item is SeparatorFilter)
      item.toJson()
    else if (item is HeaderFilter)
      item.toJson()
    else if (item is TextFilter)
      item.toJson()
    else if (item is SortFilter)
      item.toJson()
    else if (item is TriStateFilter)
      item.toJson()
    else if (item is GroupFilter)
      item.toJson()
    else if (item is CheckBoxFilter)
      item.toJson()
    else if (item is Map<Object?, Object?>)
      Map<String, Object?>.from(item),
];
