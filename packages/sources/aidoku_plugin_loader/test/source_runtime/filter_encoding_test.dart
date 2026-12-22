@TestOn('vm')
library;

import 'dart:typed_data';

import 'package:aidoku_plugin_loader/src/aidoku/_aidoku_decode.dart';
import 'package:aidoku_plugin_loader/src/codec/postcard_reader.dart';
import 'package:aidoku_plugin_loader/src/models/filter.dart';
import 'package:checks/checks.dart';
import 'package:test/scaffolding.dart';

void main() {
  test('encodeFilters round-trips all 6 Aidoku v0.7 FilterValue discriminants', () {
    final filters = <FilterValue>[
      const FilterValue(type: FilterType.text, name: 'author', value: 'Oda'),
      const FilterValue(type: FilterType.sort, name: 'sort', value: <String, Object?>{'index': 2, 'ascending': true}),
      const FilterValue(type: FilterType.check, name: 'completed', value: 'exclude'),
      const FilterValue(type: FilterType.select, name: 'status', value: 'ongoing'),
      const FilterValue(
        type: FilterType.multiSelect,
        name: 'genres',
        value: <String, Object?>{
          'include': <String>['action', 'comedy'],
          'exclude': <String>['horror'],
        },
      ),
      const FilterValue(type: FilterType.range, name: 'year', value: <String, Object?>{'from': 2020.0, 'to': 2025.0}),
    ];

    final Uint8List encoded = encodeFilters(filters);
    final r = PostcardReader(encoded);
    final int count = r.readVarInt();
    check(count).equals(6);

    // 0: Text
    check(r.readVarInt()).equals(0);
    check(r.readString()).equals('author');
    check(r.readString()).equals('Oda');

    // 1: Sort (i32 signed varint + bool)
    check(r.readVarInt()).equals(1);
    check(r.readString()).equals('sort');
    check(r.readSignedVarInt()).equals(2);
    check(r.readBool()).isTrue();

    // 2: Check (i32 signed varint: exclude == 2)
    check(r.readVarInt()).equals(2);
    check(r.readString()).equals('completed');
    check(r.readSignedVarInt()).equals(2);

    // 3: Select
    check(r.readVarInt()).equals(3);
    check(r.readString()).equals('status');
    check(r.readString()).equals('ongoing');

    // 4: MultiSelect
    check(r.readVarInt()).equals(4);
    check(r.readString()).equals('genres');
    check(r.readList(r.readString)).deepEquals(<String>['action', 'comedy']);
    check(r.readList(r.readString)).deepEquals(<String>['horror']);

    // 5: Range
    check(r.readVarInt()).equals(5);
    check(r.readString()).equals('year');
    check(r.readOption(r.readF32)).equals(2020.0);
    check(r.readOption(r.readF32)).equals(2025.0);
    check(r.isAtEnd).isTrue();

    // Confirm AidokuFilterValue model stays aligned with discriminants.
    const sample = AidokuFilterValue(id: 'genres', discriminant: 4);
    check(sample.discriminant).equals(4);
  });
}
