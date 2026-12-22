import 'package:d4rt/d4rt.dart';
import 'package:html/dom.dart';
import 'package:mangayomi_plugin_loader/src/dart_eval/bridges/bridge_helpers.dart';
import 'package:mangayomi_plugin_loader/src/host/dom_document.dart';

/// Registers Mangayomi's `MDocument`, `Document`, `MElement`, and `Element`
/// DOM bridges into a [D4rt] interpreter.
void registerDocumentBridges(D4rt interpreter) {
  final mDocumentBridge = BridgedClass(
    nativeType: MDocument,
    name: 'MDocument',
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor visitor, List<Object?> pos, Map<String, Object?> named) {
        final Object? first = argAt(pos, 0);
        if (first is Document) return MDocument(first);
        return MDocument.parse(first?.toString() ?? '');
      },
    },
    getters: <String, BridgedInstanceGetterAdapter>{
      'body': (InterpreterVisitor? _, Object target) => (target as MDocument).body,
      'documentElement': (InterpreterVisitor? _, Object target) => (target as MDocument).documentElement,
      'head': (InterpreterVisitor? _, Object target) => (target as MDocument).head,
      'parent': (InterpreterVisitor? _, Object target) => (target as MDocument).parent,
      'outerHtml': (InterpreterVisitor? _, Object target) => (target as MDocument).outerHtml,
      'text': (InterpreterVisitor? _, Object target) => (target as MDocument).text,
      'children': (InterpreterVisitor? _, Object target) => (target as MDocument).children,
    },
    methods: <String, BridgedMethodAdapter>{
      'select': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> _) =>
          (target as MDocument).select(strArg(pos, 0)),
      'selectFirst': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> _) =>
          (target as MDocument).selectFirst(strArg(pos, 0)),
      'xpath': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> _) =>
          (target as MDocument).xpath(strArg(pos, 0)),
      'xpathFirst': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> _) =>
          (target as MDocument).xpathFirst(strArg(pos, 0)),
      'getElementById': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> _) =>
          (target as MDocument).getElementById(strArg(pos, 0)),
      'getElementsByTagName': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> _) =>
          (target as MDocument).getElementsByTagName(strArg(pos, 0)),
      'getElementsByClassName': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> _) =>
          (target as MDocument).getElementsByClassName(strArg(pos, 0)),
      'attr': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> _) =>
          (target as MDocument).attr(strArg(pos, 0)),
      'hasAttr': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> _) =>
          (target as MDocument).hasAttr(strArg(pos, 0)),
    },
  );

  final htmlDocumentBridge = BridgedClass(
    nativeType: Document,
    name: 'Document',
    constructors: <String, BridgedConstructorCallable>{
      'html': (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _) => Document.html(strArg(pos, 0)),
    },
    getters: <String, BridgedInstanceGetterAdapter>{
      'body': (InterpreterVisitor? _, Object target) => (target as Document).body,
      'outerHtml': (InterpreterVisitor? _, Object target) => (target as Document).outerHtml,
    },
  );

  final mElementBridge = BridgedClass(
    nativeType: MElement,
    name: 'MElement',
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _) => MElement(argAt(pos, 0) as Element?),
    },
    getters: <String, BridgedInstanceGetterAdapter>{
      'text': (InterpreterVisitor? _, Object target) => (target as MElement).text,
      'outerHtml': (InterpreterVisitor? _, Object target) => (target as MElement).outerHtml,
      'innerHtml': (InterpreterVisitor? _, Object target) => (target as MElement).innerHtml,
      'className': (InterpreterVisitor? _, Object target) => (target as MElement).className,
      'localName': (InterpreterVisitor? _, Object target) => (target as MElement).localName,
      'namespaceUri': (InterpreterVisitor? _, Object target) => (target as MElement).namespaceUri,
      'getSrc': (InterpreterVisitor? _, Object target) => (target as MElement).getSrc,
      'getImg': (InterpreterVisitor? _, Object target) => (target as MElement).getImg,
      'getHref': (InterpreterVisitor? _, Object target) => (target as MElement).getHref,
      'getDataSrc': (InterpreterVisitor? _, Object target) => (target as MElement).getDataSrc,
      'parent': (InterpreterVisitor? _, Object target) => (target as MElement).parent,
      'nextElementSibling': (InterpreterVisitor? _, Object target) => (target as MElement).nextElementSibling,
      'previousElementSibling': (InterpreterVisitor? _, Object target) => (target as MElement).previousElementSibling,
      'children': (InterpreterVisitor? _, Object target) => (target as MElement).children,
    },
    methods: <String, BridgedMethodAdapter>{
      'select': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> _) =>
          (target as MElement).select(strArg(pos, 0)),
      'selectFirst': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> _) =>
          (target as MElement).selectFirst(strArg(pos, 0)),
      'attr': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> _) =>
          (target as MElement).attr(strArg(pos, 0)),
      'hasAttr': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> _) =>
          (target as MElement).hasAttr(strArg(pos, 0)),
      'xpath': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> _) =>
          (target as MElement).xpath(strArg(pos, 0)),
      'xpathFirst': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> _) =>
          (target as MElement).xpathFirst(strArg(pos, 0)),
      'getElementsByTagName': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> _) =>
          (target as MElement).getElementsByTagName(strArg(pos, 0)),
      'getElementsByClassName': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> _) =>
          (target as MElement).getElementsByClassName(strArg(pos, 0)),
    },
  );

  final htmlElementBridge = BridgedClass(
    nativeType: Element,
    name: 'Element',
    getters: <String, BridgedInstanceGetterAdapter>{
      'text': (InterpreterVisitor? _, Object target) => (target as Element).text,
      'outerHtml': (InterpreterVisitor? _, Object target) => (target as Element).outerHtml,
      'innerHtml': (InterpreterVisitor? _, Object target) => (target as Element).innerHtml,
      'className': (InterpreterVisitor? _, Object target) => (target as Element).className,
      'localName': (InterpreterVisitor? _, Object target) => (target as Element).localName,
      'attributes': (InterpreterVisitor? _, Object target) => (target as Element).attributes,
    },
  );

  interpreter
    ..registerBridgedClass(mDocumentBridge, mangayomiBridgeLibrary)
    ..registerBridgedClass(htmlDocumentBridge, mangayomiBridgeLibrary)
    ..registerBridgedClass(mElementBridge, mangayomiBridgeLibrary)
    ..registerBridgedClass(htmlElementBridge, mangayomiBridgeLibrary);
}
