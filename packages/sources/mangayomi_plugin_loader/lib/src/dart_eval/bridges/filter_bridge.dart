import 'package:d4rt/d4rt.dart';
import 'package:mangayomi_plugin_loader/src/dart_eval/bridges/bridge_helpers.dart';
import 'package:mangayomi_plugin_loader/src/models/m_filter.dart';

/// Registers Mangayomi's filter model classes (`FilterList`, `SelectFilter`,
/// `SelectFilterOption`, `SeparatorFilter`, `HeaderFilter`, `TextFilter`,
/// `SortFilter`, `SortState`, `TriStateFilter`, `GroupFilter`,
/// `CheckBoxFilter`) into [interpreter].
void registerFilterBridges(D4rt interpreter) {
  final filterListBridge = BridgedClass(
    nativeType: MFilterList,
    name: 'FilterList',
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _) =>
          MFilterList(argAt(pos, 0) as List<Object?>? ?? <Object?>[]),
    },
    getters: <String, BridgedInstanceGetterAdapter>{
      'filters': (InterpreterVisitor? _, Object target) => (target as MFilterList).filters,
    },
    setters: <String, BridgedInstanceSetterAdapter>{
      'filters': (InterpreterVisitor? _, Object target, Object? v) {
        (target as MFilterList).filters = unwrapBridged(v) as List<Object?>? ?? <Object?>[];
      },
    },
  );

  final selectFilterBridge = BridgedClass(
    nativeType: SelectFilter,
    name: 'SelectFilter',
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> named) => SelectFilter(
        strArgOrNull(pos, 0),
        strArg(pos, 1),
        intArg(pos, 2),
        argAt(pos, 3) as List<Object?>? ?? <Object?>[],
        strArgOrNull(pos, 4) ?? named['typeName']?.toString() ?? 'SelectFilter',
      ),
    },
    getters: <String, BridgedInstanceGetterAdapter>{
      'type': (InterpreterVisitor? _, Object target) => (target as SelectFilter).type,
      'name': (InterpreterVisitor? _, Object target) => (target as SelectFilter).name,
      'state': (InterpreterVisitor? _, Object target) => (target as SelectFilter).state,
      'values': (InterpreterVisitor? _, Object target) => (target as SelectFilter).values,
      'typeName': (InterpreterVisitor? _, Object target) => (target as SelectFilter).typeName,
    },
    setters: <String, BridgedInstanceSetterAdapter>{
      'state': (InterpreterVisitor? _, Object target, Object? v) {
        (target as SelectFilter).state = (unwrapBridged(v) as num?)?.toInt() ?? 0;
      },
    },
  );

  final selectOptionBridge = BridgedClass(
    nativeType: SelectFilterOption,
    name: 'SelectFilterOption',
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> named) => SelectFilterOption(
        strArg(pos, 0),
        strArg(pos, 1),
        strArgOrNull(pos, 2) ?? named['typeName']?.toString() ?? 'SelectOption',
      ),
    },
    getters: <String, BridgedInstanceGetterAdapter>{
      'name': (InterpreterVisitor? _, Object target) => (target as SelectFilterOption).name,
      'value': (InterpreterVisitor? _, Object target) => (target as SelectFilterOption).value,
      'typeName': (InterpreterVisitor? _, Object target) => (target as SelectFilterOption).typeName,
    },
  );

  final separatorBridge = BridgedClass(
    nativeType: SeparatorFilter,
    name: 'SeparatorFilter',
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> named) => SeparatorFilter(
        strArgOrNull(pos, 0) ?? 'SeparatorFilter',
        named['type']?.toString() ?? '',
      ),
    },
    getters: <String, BridgedInstanceGetterAdapter>{
      'type': (InterpreterVisitor? _, Object target) => (target as SeparatorFilter).type,
      'typeName': (InterpreterVisitor? _, Object target) => (target as SeparatorFilter).typeName,
    },
  );

  final headerBridge = BridgedClass(
    nativeType: HeaderFilter,
    name: 'HeaderFilter',
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> named) => HeaderFilter(
        strArg(pos, 0),
        strArgOrNull(pos, 1) ?? 'HeaderFilter',
        named['type']?.toString() ?? '',
      ),
    },
    getters: <String, BridgedInstanceGetterAdapter>{
      'type': (InterpreterVisitor? _, Object target) => (target as HeaderFilter).type,
      'name': (InterpreterVisitor? _, Object target) => (target as HeaderFilter).name,
      'typeName': (InterpreterVisitor? _, Object target) => (target as HeaderFilter).typeName,
    },
  );

  final textFilterBridge = BridgedClass(
    nativeType: TextFilter,
    name: 'TextFilter',
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> named) => TextFilter(
        strArgOrNull(pos, 0),
        strArg(pos, 1),
        strArgOrNull(pos, 2) ?? 'TextFilter',
        named['state']?.toString() ?? '',
      ),
    },
    getters: <String, BridgedInstanceGetterAdapter>{
      'type': (InterpreterVisitor? _, Object target) => (target as TextFilter).type,
      'name': (InterpreterVisitor? _, Object target) => (target as TextFilter).name,
      'state': (InterpreterVisitor? _, Object target) => (target as TextFilter).state,
      'typeName': (InterpreterVisitor? _, Object target) => (target as TextFilter).typeName,
    },
    setters: <String, BridgedInstanceSetterAdapter>{
      'state': (InterpreterVisitor? _, Object target, Object? v) {
        (target as TextFilter).state = unwrapBridged(v)?.toString() ?? '';
      },
    },
  );

  final sortStateBridge = BridgedClass(
    nativeType: SortState,
    name: 'SortState',
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _) => SortState(
        intArg(pos, 0),
        boolArg(pos, 1),
        strArgOrNull(pos, 2) ?? 'SortState',
      ),
    },
    getters: <String, BridgedInstanceGetterAdapter>{
      'index': (InterpreterVisitor? _, Object target) => (target as SortState).index,
      'ascending': (InterpreterVisitor? _, Object target) => (target as SortState).ascending,
      'typeName': (InterpreterVisitor? _, Object target) => (target as SortState).typeName,
    },
  );

  final sortFilterBridge = BridgedClass(
    nativeType: SortFilter,
    name: 'SortFilter',
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _) => SortFilter(
        strArgOrNull(pos, 0),
        strArg(pos, 1),
        argAt(pos, 2) as SortState? ?? SortState(0, false),
        argAt(pos, 3) as List<Object?>? ?? <Object?>[],
        strArgOrNull(pos, 4) ?? 'SortFilter',
      ),
    },
    getters: <String, BridgedInstanceGetterAdapter>{
      'type': (InterpreterVisitor? _, Object target) => (target as SortFilter).type,
      'name': (InterpreterVisitor? _, Object target) => (target as SortFilter).name,
      'state': (InterpreterVisitor? _, Object target) => (target as SortFilter).state,
      'values': (InterpreterVisitor? _, Object target) => (target as SortFilter).values,
      'typeName': (InterpreterVisitor? _, Object target) => (target as SortFilter).typeName,
    },
  );

  final triStateBridge = BridgedClass(
    nativeType: TriStateFilter,
    name: 'TriStateFilter',
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> named) => TriStateFilter(
        strArgOrNull(pos, 0),
        strArg(pos, 1),
        strArg(pos, 2),
        strArgOrNull(pos, 3) ?? 'TriState',
        (unwrapBridged(named['state']) as num?)?.toInt() ?? 0,
      ),
    },
    getters: <String, BridgedInstanceGetterAdapter>{
      'type': (InterpreterVisitor? _, Object target) => (target as TriStateFilter).type,
      'name': (InterpreterVisitor? _, Object target) => (target as TriStateFilter).name,
      'value': (InterpreterVisitor? _, Object target) => (target as TriStateFilter).value,
      'state': (InterpreterVisitor? _, Object target) => (target as TriStateFilter).state,
      'typeName': (InterpreterVisitor? _, Object target) => (target as TriStateFilter).typeName,
    },
  );

  final groupFilterBridge = BridgedClass(
    nativeType: GroupFilter,
    name: 'GroupFilter',
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _) => GroupFilter(
        strArgOrNull(pos, 0),
        strArg(pos, 1),
        argAt(pos, 2) as List<Object?>? ?? <Object?>[],
        strArgOrNull(pos, 3) ?? 'GroupFilter',
      ),
    },
    getters: <String, BridgedInstanceGetterAdapter>{
      'type': (InterpreterVisitor? _, Object target) => (target as GroupFilter).type,
      'name': (InterpreterVisitor? _, Object target) => (target as GroupFilter).name,
      'state': (InterpreterVisitor? _, Object target) => (target as GroupFilter).state,
      'typeName': (InterpreterVisitor? _, Object target) => (target as GroupFilter).typeName,
    },
  );

  final checkBoxBridge = BridgedClass(
    nativeType: CheckBoxFilter,
    name: 'CheckBoxFilter',
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> named) => CheckBoxFilter(
        strArgOrNull(pos, 0),
        strArg(pos, 1),
        strArg(pos, 2),
        strArgOrNull(pos, 3) ?? 'CheckBox',
        unwrapBridged(named['state']) == true,
      ),
    },
    getters: <String, BridgedInstanceGetterAdapter>{
      'type': (InterpreterVisitor? _, Object target) => (target as CheckBoxFilter).type,
      'name': (InterpreterVisitor? _, Object target) => (target as CheckBoxFilter).name,
      'value': (InterpreterVisitor? _, Object target) => (target as CheckBoxFilter).value,
      'state': (InterpreterVisitor? _, Object target) => (target as CheckBoxFilter).state,
      'typeName': (InterpreterVisitor? _, Object target) => (target as CheckBoxFilter).typeName,
    },
  );

  interpreter
    ..registerBridgedClass(filterListBridge, mangayomiBridgeLibrary)
    ..registerBridgedClass(selectFilterBridge, mangayomiBridgeLibrary)
    ..registerBridgedClass(selectOptionBridge, mangayomiBridgeLibrary)
    ..registerBridgedClass(separatorBridge, mangayomiBridgeLibrary)
    ..registerBridgedClass(headerBridge, mangayomiBridgeLibrary)
    ..registerBridgedClass(textFilterBridge, mangayomiBridgeLibrary)
    ..registerBridgedClass(sortStateBridge, mangayomiBridgeLibrary)
    ..registerBridgedClass(sortFilterBridge, mangayomiBridgeLibrary)
    ..registerBridgedClass(triStateBridge, mangayomiBridgeLibrary)
    ..registerBridgedClass(groupFilterBridge, mangayomiBridgeLibrary)
    ..registerBridgedClass(checkBoxBridge, mangayomiBridgeLibrary);
}
