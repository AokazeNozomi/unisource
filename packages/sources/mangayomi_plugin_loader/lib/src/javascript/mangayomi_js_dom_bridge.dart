import 'package:js_source_runtime/js_source_runtime.dart';
import 'package:mangayomi_plugin_loader/src/host/dom_document.dart';
import 'package:quickjs/quickjs.dart';

/// Installs Mangayomi's synchronous `__myDom.*` HTML DOM + XPath host bridge
/// onto [runtime], storing transient [MElement] handles in [dom].
void installMangayomiJsDomBridge(SourceJsRuntime runtime, DomHandleTable dom) {
  void sync(String path, JsValue Function(JsContext c, List<JsValue> args) fn) {
    runtime.installGlobal(
      path,
      runtime.context.newHostFunction(
        path.split('.').last,
        (JsContext c, JsValue self, List<JsValue> args) => fn(c, args),
      ),
    );
  }

  String jsStr(List<JsValue> args, int index) => index < args.length ? args[index].toDartString() : '';
  int jsInt(JsContext c, List<JsValue> args, int index) =>
      index < args.length ? ((c.toDart(args[index]) as num?)?.toInt() ?? 0) : 0;

  sync('__myDom.clear', (JsContext c, List<JsValue> args) {
    dom.clear();
    return c.undefined();
  });
  sync('__myDom.docElement', (JsContext c, List<JsValue> args) {
    final doc = MDocument.parse(jsStr(args, 0));
    final MElement? el = switch (jsStr(args, 1)) {
      'body' => doc.body,
      'documentElement' => doc.documentElement,
      'head' => doc.head,
      _ => doc.parent,
    };
    return c.fromDart(dom.store(el));
  });
  sync('__myDom.docString', (JsContext c, List<JsValue> args) {
    final doc = MDocument.parse(jsStr(args, 0));
    return c.string(jsStr(args, 1) == 'text' ? doc.text : doc.outerHtml);
  });
  sync('__myDom.docSelectFirst', (JsContext c, List<JsValue> args) {
    final doc = MDocument.parse(jsStr(args, 0));
    return c.fromDart(dom.store(doc.selectFirst(jsStr(args, 1))));
  });
  sync('__myDom.docSelect', (JsContext c, List<JsValue> args) {
    final doc = MDocument.parse(jsStr(args, 0));
    final keys = <int>[for (final MElement e in doc.select(jsStr(args, 1))) dom.store(e)];
    return c.fromDart(keys);
  });
  sync('__myDom.docXpath', (JsContext c, List<JsValue> args) {
    return c.fromDart(MDocument.parse(jsStr(args, 0)).xpath(jsStr(args, 1)));
  });
  sync('__myDom.docXpathFirst', (JsContext c, List<JsValue> args) {
    return c.string(MDocument.parse(jsStr(args, 0)).xpathFirst(jsStr(args, 1)));
  });
  sync('__myDom.docBy', (JsContext c, List<JsValue> args) {
    final doc = MDocument.parse(jsStr(args, 0));
    final String name = jsStr(args, 2);
    final List<MElement> list = switch (jsStr(args, 1)) {
      'children' => doc.children,
      'getElementsByTagName' => doc.getElementsByTagName(name),
      _ => doc.getElementsByClassName(name),
    };
    return c.fromDart(<int>[for (final MElement e in list) dom.store(e)]);
  });
  sync('__myDom.docById', (JsContext c, List<JsValue> args) {
    return c.fromDart(dom.store(MDocument.parse(jsStr(args, 0)).getElementById(jsStr(args, 1))));
  });
  sync('__myDom.docAttr', (JsContext c, List<JsValue> args) {
    return c.string(MDocument.parse(jsStr(args, 0)).attr(jsStr(args, 1)));
  });
  sync('__myDom.docHasAttr', (JsContext c, List<JsValue> args) {
    return c.boolean(MDocument.parse(jsStr(args, 0)).hasAttr(jsStr(args, 1)));
  });

  sync('__myDom.eleString', (JsContext c, List<JsValue> args) {
    final MElement? el = dom.get(jsInt(c, args, 1));
    final String value = switch (jsStr(args, 0)) {
      'text' => el?.text ?? '',
      'innerHtml' => el?.innerHtml ?? '',
      'outerHtml' => el?.outerHtml ?? '',
      'className' => el?.className ?? '',
      'localName' => el?.localName ?? '',
      'namespaceUri' => el?.namespaceUri ?? '',
      'getSrc' => el?.getSrc ?? '',
      'getImg' => el?.getImg ?? '',
      'getHref' => el?.getHref ?? '',
      _ => el?.getDataSrc ?? '',
    };
    return c.string(value);
  });
  sync('__myDom.eleSibling', (JsContext c, List<JsValue> args) {
    final MElement? el = dom.get(jsInt(c, args, 1));
    final MElement? next = switch (jsStr(args, 0)) {
      'parent' => el?.parent,
      'nextElementSibling' => el?.nextElementSibling,
      _ => el?.previousElementSibling,
    };
    return c.fromDart(dom.store(next));
  });
  sync('__myDom.eleBy', (JsContext c, List<JsValue> args) {
    final MElement? el = dom.get(jsInt(c, args, 2));
    final String name = jsStr(args, 1);
    final List<MElement> list = switch (jsStr(args, 0)) {
      'children' => el?.children ?? const <MElement>[],
      'getElementsByTagName' => el?.getElementsByTagName(name) ?? const <MElement>[],
      _ => el?.getElementsByClassName(name) ?? const <MElement>[],
    };
    return c.fromDart(<int>[for (final MElement e in list) dom.store(e)]);
  });
  sync('__myDom.eleSelectFirst', (JsContext c, List<JsValue> args) {
    final MElement? el = dom.get(jsInt(c, args, 1));
    return c.fromDart(dom.store(el?.selectFirst(jsStr(args, 0))));
  });
  sync('__myDom.eleSelect', (JsContext c, List<JsValue> args) {
    final MElement? el = dom.get(jsInt(c, args, 1));
    final List<MElement> list = el?.select(jsStr(args, 0)) ?? const <MElement>[];
    return c.fromDart(<int>[for (final MElement e in list) dom.store(e)]);
  });
  sync('__myDom.eleAttr', (JsContext c, List<JsValue> args) {
    final MElement? el = dom.get(jsInt(c, args, 1));
    return c.string(el?.attr(jsStr(args, 0)) ?? '');
  });
  sync('__myDom.eleHasAttr', (JsContext c, List<JsValue> args) {
    final MElement? el = dom.get(jsInt(c, args, 1));
    return c.boolean(el?.hasAttr(jsStr(args, 0)) ?? false);
  });
  sync('__myDom.eleXpath', (JsContext c, List<JsValue> args) {
    final MElement? el = dom.get(jsInt(c, args, 1));
    return c.fromDart(el?.xpath(jsStr(args, 0)) ?? const <String>[]);
  });
  sync('__myDom.eleXpathFirst', (JsContext c, List<JsValue> args) {
    final MElement? el = dom.get(jsInt(c, args, 1));
    return c.string(el?.xpathFirst(jsStr(args, 0)) ?? '');
  });
}
