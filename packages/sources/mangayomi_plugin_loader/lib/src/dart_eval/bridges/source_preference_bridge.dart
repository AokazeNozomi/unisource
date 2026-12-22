import 'package:d4rt/d4rt.dart';
import 'package:mangayomi_plugin_loader/src/dart_eval/bridges/bridge_helpers.dart';
import 'package:mangayomi_plugin_loader/src/models/source_preference.dart';

/// Registers Mangayomi's source preference classes into [interpreter].
void registerSourcePreferenceBridges(D4rt interpreter) {
  final sourcePrefBridge = BridgedClass(
    nativeType: SourcePreference,
    name: 'SourcePreference',
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor _, List<Object?> _, Map<String, Object?> named) => SourcePreference(
        key: unwrapBridged(named['key'])?.toString(),
        checkBoxPreference: unwrapBridged(named['checkBoxPreference']) as CheckBoxPreference?,
        switchPreferenceCompat: unwrapBridged(named['switchPreferenceCompat']) as SwitchPreferenceCompat?,
        listPreference: unwrapBridged(named['listPreference']) as ListPreference?,
        multiSelectListPreference: unwrapBridged(named['multiSelectListPreference']) as MultiSelectListPreference?,
        editTextPreference: unwrapBridged(named['editTextPreference']) as EditTextPreference?,
      ),
    },
    getters: <String, BridgedInstanceGetterAdapter>{
      'key': (InterpreterVisitor? _, Object target) => (target as SourcePreference).key,
      'checkBoxPreference': (InterpreterVisitor? _, Object target) => (target as SourcePreference).checkBoxPreference,
      'switchPreferenceCompat': (InterpreterVisitor? _, Object target) =>
          (target as SourcePreference).switchPreferenceCompat,
      'listPreference': (InterpreterVisitor? _, Object target) => (target as SourcePreference).listPreference,
      'multiSelectListPreference': (InterpreterVisitor? _, Object target) =>
          (target as SourcePreference).multiSelectListPreference,
      'editTextPreference': (InterpreterVisitor? _, Object target) => (target as SourcePreference).editTextPreference,
    },
  );

  final checkBoxPrefBridge = BridgedClass(
    nativeType: CheckBoxPreference,
    name: 'CheckBoxPreference',
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor _, List<Object?> _, Map<String, Object?> named) => SourcePreference(
        key: unwrapBridged(named['key'])?.toString(),
        checkBoxPreference: CheckBoxPreference(
          key: unwrapBridged(named['key'])?.toString(),
          title: unwrapBridged(named['title'])?.toString(),
          summary: unwrapBridged(named['summary'])?.toString(),
          value: unwrapBridged(named['value']) as bool?,
        ),
      ),
    },
  );

  final switchPrefBridge = BridgedClass(
    nativeType: SwitchPreferenceCompat,
    name: 'SwitchPreferenceCompat',
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor _, List<Object?> _, Map<String, Object?> named) => SourcePreference(
        key: unwrapBridged(named['key'])?.toString(),
        switchPreferenceCompat: SwitchPreferenceCompat(
          key: unwrapBridged(named['key'])?.toString(),
          title: unwrapBridged(named['title'])?.toString(),
          summary: unwrapBridged(named['summary'])?.toString(),
          value: unwrapBridged(named['value']) as bool?,
        ),
      ),
    },
  );

  final listPrefBridge = BridgedClass(
    nativeType: ListPreference,
    name: 'ListPreference',
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor _, List<Object?> _, Map<String, Object?> named) => SourcePreference(
        key: unwrapBridged(named['key'])?.toString(),
        listPreference: ListPreference(
          key: unwrapBridged(named['key'])?.toString(),
          title: unwrapBridged(named['title'])?.toString(),
          summary: unwrapBridged(named['summary'])?.toString(),
          valueIndex: (unwrapBridged(named['valueIndex']) as num?)?.toInt(),
          entries: stringListFrom(named['entries']),
          entryValues: stringListFrom(named['entryValues']),
        ),
      ),
    },
  );

  final multiSelectPrefBridge = BridgedClass(
    nativeType: MultiSelectListPreference,
    name: 'MultiSelectListPreference',
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor _, List<Object?> _, Map<String, Object?> named) => SourcePreference(
        key: unwrapBridged(named['key'])?.toString(),
        multiSelectListPreference: MultiSelectListPreference(
          key: unwrapBridged(named['key'])?.toString(),
          title: unwrapBridged(named['title'])?.toString(),
          summary: unwrapBridged(named['summary'])?.toString(),
          entries: stringListFrom(named['entries']),
          entryValues: stringListFrom(named['entryValues']),
          values: stringListFrom(named['values']),
        ),
      ),
    },
  );

  final editTextPrefBridge = BridgedClass(
    nativeType: EditTextPreference,
    name: 'EditTextPreference',
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor _, List<Object?> _, Map<String, Object?> named) => SourcePreference(
        key: unwrapBridged(named['key'])?.toString(),
        editTextPreference: EditTextPreference(
          key: unwrapBridged(named['key'])?.toString(),
          title: unwrapBridged(named['title'])?.toString(),
          summary: unwrapBridged(named['summary'])?.toString(),
          value: unwrapBridged(named['value'])?.toString(),
          dialogTitle: unwrapBridged(named['dialogTitle'])?.toString(),
          dialogMessage: unwrapBridged(named['dialogMessage'])?.toString(),
          text: unwrapBridged(named['text'])?.toString(),
        ),
      ),
    },
  );

  interpreter
    ..registerBridgedClass(sourcePrefBridge, mangayomiBridgeLibrary)
    ..registerBridgedClass(checkBoxPrefBridge, mangayomiBridgeLibrary)
    ..registerBridgedClass(switchPrefBridge, mangayomiBridgeLibrary)
    ..registerBridgedClass(listPrefBridge, mangayomiBridgeLibrary)
    ..registerBridgedClass(multiSelectPrefBridge, mangayomiBridgeLibrary)
    ..registerBridgedClass(editTextPrefBridge, mangayomiBridgeLibrary);
}
