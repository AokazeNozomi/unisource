import 'package:html/dom.dart';
import 'package:html/parser.dart' as html_parser;
import 'package:mangayomi_plugin_loader/src/host/text_helpers.dart';
import 'package:pseudom/pseudom.dart' as pseudom;
import 'package:xpath_selector/xpath_selector.dart';
import 'package:xpath_selector_html_parser/xpath_selector_html_parser.dart';

bool _pseudoInitialized = false;

/// Registers Mangayomi's Jsoup-compatible pseudo-selectors with `pseudom` once
/// per isolate (`:has`, `:not`, `:contains`, `:containsOwn`, `:matches`,
/// `:containsData`, `:containsWholeText`, `:containsWholeOwnText`,
/// `:nth-child`, `:nth-last-child`, `:nth-of-type`, `:nth-last-of-type`).
void ensureMangayomiPseudoSelectors() {
  if (_pseudoInitialized) return;
  _pseudoInitialized = true;

  (int, int) parseNth(String raw) {
    final String arg = raw.toLowerCase().replaceAll(' ', '');
    if (arg == 'odd') return (2, 1);
    if (arg == 'even') return (2, 0);
    final RegExpMatch? match = RegExp(r'^(\d*)n([+-]?\d+)?$').firstMatch(arg);
    if (match != null) {
      final String? aStr = match.group(1);
      final int a = aStr == null || aStr.isEmpty ? 1 : int.parse(aStr);
      final String? bStr = match.group(2);
      final int b = bStr == null ? 0 : int.parse(bStr);
      return (a, b);
    }
    final int? n = int.tryParse(arg);
    return n != null ? (0, n) : (0, 0);
  }

  bool matchesNth(int index, int a, int b) {
    if (a == 0) return index == b;
    final int diff = index - b;
    return diff % a == 0 && diff ~/ a >= 0;
  }

  String wholeText(Element element) =>
      element.nodes.map((Node node) => node is Text ? node.text : (node is Element ? wholeText(node) : '')).join();

  String wholeOwnText(Element element) => element.nodes.whereType<Text>().map((Text t) => t.text).join();

  pseudom.PseudoSelector.handlers['nth-child'] = (Element element, String? args) {
    if (args == null || element.parent == null) return false;
    final int index = element.parent!.children.indexOf(element) + 1;
    final (int a, int b) = parseNth(args);
    return matchesNth(index, a, b);
  };
  pseudom.PseudoSelector.handlers['nth-last-child'] = (Element element, String? args) {
    if (args == null || element.parent == null) return false;
    final List<Element> siblings = element.parent!.children;
    final int index = siblings.length - siblings.indexOf(element);
    final (int a, int b) = parseNth(args);
    return matchesNth(index, a, b);
  };
  pseudom.PseudoSelector.handlers['nth-of-type'] = (Element element, String? args) {
    if (args == null || element.parent == null) return false;
    final List<Element> siblings = element.parent!.children
        .where((Element e) => e.localName == element.localName)
        .toList();
    final int index = siblings.indexOf(element) + 1;
    final (int a, int b) = parseNth(args);
    return matchesNth(index, a, b);
  };
  pseudom.PseudoSelector.handlers['nth-last-of-type'] = (Element element, String? args) {
    if (args == null || element.parent == null) return false;
    final List<Element> siblings = element.parent!.children
        .where((Element e) => e.localName == element.localName)
        .toList();
    final int index = siblings.length - siblings.indexOf(element);
    final (int a, int b) = parseNth(args);
    return matchesNth(index, a, b);
  };
  bool matchesSelf(Element element, pseudom.SelectorGroups parsed) {
    Element? root;
    for (final pseudom.SelectorGroup group in parsed.groups) {
      if (group.selectors.isEmpty) continue;
      if (group.selectors.length == 1) {
        if (group.selectors.single.matches(element)) return true;
      } else {
        if (root == null) {
          var cur = element;
          while (cur.parent != null) {
            cur = cur.parent!;
          }
          root = cur;
        }
        if (group.select(root).contains(element)) return true;
      }
    }
    return false;
  }

  pseudom.PseudoSelector.handlers['has'] = (Element element, String? args) {
    if (args == null || args.trim().isEmpty) return false;
    return pseudom.parse(_rewriteNotPseudo(args)).selectFirst(element) != null;
  };
  bool notHandler(Element element, String? args) {
    if (args == null || args.trim().isEmpty) return false;
    return !matchesSelf(element, pseudom.parse(_rewriteNotPseudo(args)));
  }

  pseudom.PseudoSelector.handlers['not'] = notHandler;
  // pseudom's ANTLR CSS grammar parses `:not(...)` via the `negation` rule
  // rather than `functionalPseudo`, and its visitor never overrides
  // `visitNegation`, merging the negated class/tag into the positive selector.
  // Rewriting unquoted `:not(` to `:mangayominot(` routes it through
  // `functionalPseudo` so `notHandler` actually runs.
  pseudom.PseudoSelector.handlers['mangayominot'] = notHandler;
  pseudom.PseudoSelector.handlers['contains'] = (Element element, String? args) {
    return element.text.toLowerCase().contains((args ?? '').toLowerCase());
  };
  pseudom.PseudoSelector.handlers['containsOwn'] = (Element element, String? args) {
    return wholeOwnText(element).toLowerCase().contains((args ?? '').toLowerCase());
  };
  pseudom.PseudoSelector.handlers['containsData'] = (Element element, String? args) {
    if (element.localName != 'script' && element.localName != 'style') return false;
    return element.text.toLowerCase().contains((args ?? '').toLowerCase());
  };
  pseudom.PseudoSelector.handlers['containsWholeText'] = (Element element, String? args) {
    return wholeText(element).contains(args ?? '');
  };
  pseudom.PseudoSelector.handlers['containsWholeOwnText'] = (Element element, String? args) {
    return wholeOwnText(element).contains(args ?? '');
  };
  pseudom.PseudoSelector.handlers['matches'] = (Element element, String? args) {
    if (args == null) return false;
    final String text = element.text;
    if (text.length > MangayomiTextHelpers.maxRegexInputLength) return false;
    final RegExp? regex = MangayomiTextHelpers.compileSafeRegExp(args, caseSensitive: false);
    if (regex == null) return false;
    try {
      return regex.hasMatch(text);
    } on Object {
      return false;
    }
  };
  pseudom.PseudoSelector.handlers['matchesOwn'] = (Element element, String? args) {
    if (args == null) return false;
    final String text = wholeOwnText(element);
    if (text.length > MangayomiTextHelpers.maxRegexInputLength) return false;
    final RegExp? regex = MangayomiTextHelpers.compileSafeRegExp(args, caseSensitive: false);
    if (regex == null) return false;
    try {
      return regex.hasMatch(text);
    } on Object {
      return false;
    }
  };
}

/// Mangayomi-compatible parsed HTML document shared by both JS (`Document`) and
/// Dart (`MDocument`) extension bridges.
final class MDocument {
  MDocument(this.document);

  factory MDocument.parse(String html) {
    ensureMangayomiPseudoSelectors();
    return MDocument(html_parser.parse(html));
  }

  final Document document;

  MElement? get body => document.body == null ? null : MElement(document.body);
  MElement? get documentElement => document.documentElement == null ? null : MElement(document.documentElement);
  MElement? get head => document.head == null ? null : MElement(document.head);
  MElement? get parent => document.parent == null ? null : MElement(document.parent);

  String get outerHtml => document.outerHtml;
  String get text => document.body?.text ?? document.documentElement?.text ?? '';

  List<MElement> get children => <MElement>[for (final Element e in document.children) MElement(e)];

  List<MElement> select(String selector) {
    ensureMangayomiPseudoSelectors();
    try {
      return <MElement>[for (final Element e in _selectElements(document, selector)) MElement(e)];
    } on Object {
      return const <MElement>[];
    }
  }

  MElement? selectFirst(String selector) {
    ensureMangayomiPseudoSelectors();
    try {
      final Element? el = _selectFirstElement(document, selector);
      return el == null ? null : MElement(el);
    } on Object {
      return null;
    }
  }

  List<String> xpath(String expression) => queryXPathHtml(document.outerHtml, expression);

  String xpathFirst(String expression) {
    final List<String> all = xpath(expression);
    return all.isEmpty ? '' : all.first;
  }

  MElement? getElementById(String id) {
    final Element? el = document.getElementById(id);
    return el == null ? null : MElement(el);
  }

  List<MElement> getElementsByTagName(String tag) => <MElement>[
    for (final Element e in document.getElementsByTagName(tag)) MElement(e),
  ];

  List<MElement> getElementsByClassName(String className) => <MElement>[
    for (final Element e in document.getElementsByClassName(className)) MElement(e),
  ];

  String attr(String name) => document.documentElement?.attributes[name] ?? '';

  bool hasAttr(String name) => document.documentElement?.attributes.containsKey(name) ?? false;
}

/// Mangayomi-compatible HTML element shared by JS (`Element`) and Dart
/// (`MElement`).
final class MElement {
  MElement(this.element);

  final Element? element;

  String get text => element?.text ?? '';
  String get outerHtml => element?.outerHtml ?? '';
  String get innerHtml => element?.innerHtml ?? '';
  String get className => element?.className ?? '';
  String get localName => element?.localName ?? '';
  String get namespaceUri => element?.namespaceUri ?? '';

  MElement? get parent => element?.parent == null ? null : MElement(element!.parent);
  MElement? get nextElementSibling =>
      element?.nextElementSibling == null ? null : MElement(element!.nextElementSibling);
  MElement? get previousElementSibling =>
      element?.previousElementSibling == null ? null : MElement(element!.previousElementSibling);

  List<MElement> get children => <MElement>[
    for (final Element e in element?.children ?? const <Element>[]) MElement(e),
  ];

  String? attr(String name) => element?.attributes[name];

  bool hasAttr(String name) => element?.attributes.containsKey(name) ?? false;

  /// Mangayomi's `getSrc` getter: inspects common lazy-load image attributes
  /// before falling back to `src`.
  String get getSrc => _extractImageUrl(element, preferDataSrc: false);

  /// Mangayomi's `getDataSrc` getter: prioritizes `data-src` and lazy
  /// attributes.
  String get getDataSrc => _extractImageUrl(element, preferDataSrc: true);

  /// Mangayomi's `getImg` getter: inspects `src` or nested `<img>`.
  String get getImg {
    final Element? el = element;
    if (el == null) return '';
    if (el.localName == 'img') return _extractImageUrl(el, preferDataSrc: false);
    final Element? img = el.querySelector('img');
    return img == null ? _extractImageUrl(el, preferDataSrc: false) : _extractImageUrl(img, preferDataSrc: false);
  }

  /// Mangayomi's `getHref` getter.
  String get getHref {
    final Element? el = element;
    if (el == null) return '';
    final String? direct = el.attributes['href'];
    if (direct != null && direct.isNotEmpty) return direct;
    final Element? anchor = el.querySelector('a[href]');
    return anchor?.attributes['href'] ?? '';
  }

  List<MElement> select(String selector) {
    final Element? el = element;
    if (el == null) return const <MElement>[];
    ensureMangayomiPseudoSelectors();
    try {
      return <MElement>[for (final Element child in _selectElements(el, selector)) MElement(child)];
    } on Object {
      return const <MElement>[];
    }
  }

  MElement? selectFirst(String selector) {
    final Element? el = element;
    if (el == null) return null;
    ensureMangayomiPseudoSelectors();
    try {
      final Element? child = _selectFirstElement(el, selector);
      return child == null ? null : MElement(child);
    } on Object {
      return null;
    }
  }

  List<String> xpath(String expression) {
    final Element? el = element;
    if (el == null) return const <String>[];
    return queryXPathHtml(el.outerHtml, expression);
  }

  String xpathFirst(String expression) {
    final List<String> all = xpath(expression);
    return all.isEmpty ? '' : all.first;
  }

  List<MElement> getElementsByTagName(String tag) => <MElement>[
    for (final Element e in element?.getElementsByTagName(tag) ?? const <Element>[]) MElement(e),
  ];

  List<MElement> getElementsByClassName(String className) => <MElement>[
    for (final Element e in element?.getElementsByClassName(className) ?? const <Element>[]) MElement(e),
  ];
}

/// Evaluates an XPath expression against an HTML snippet, matching Mangayomi's
/// `MBridge.xpath(html, expr)` return conventions.
List<String> queryXPathHtml(String html, String expression) {
  try {
    final HtmlXPath parsed = HtmlXPath.html(html);
    final XPathResult<Node> query = parsed.query(expression);
    if (query.nodes.length > 1) {
      return <String>[
        for (final String? attr in query.attrs)
          if (attr != null) attr.trim(),
      ];
    }
    if (query.nodes.length == 1) {
      final String attr = query.attr?.trim() ?? '';
      return attr.isEmpty ? const <String>[] : <String>[attr];
    }
    return const <String>[];
  } on Object {
    return const <String>[];
  }
}

/// Rewrites unquoted `:not(` (case-insensitive) to `:mangayominot(` so
/// `pseudom` dispatches it to our `PseudoSelector` handler instead of its
/// broken `negation` AST visitor.
String _rewriteNotPseudo(String selector) {
  if (!selector.toLowerCase().contains(':not(')) return selector;
  final out = StringBuffer();
  String? quote;
  var i = 0;
  while (i < selector.length) {
    final String ch = selector[i];
    if (quote != null) {
      out.write(ch);
      if (ch == r'\' && i + 1 < selector.length) {
        out.write(selector[++i]);
      } else if (ch == quote) {
        quote = null;
      }
      i++;
      continue;
    }
    if (ch == '"' || ch == "'") {
      quote = ch;
      out.write(ch);
      i++;
      continue;
    }
    if (ch == ':' && i + 5 <= selector.length && selector.substring(i, i + 5).toLowerCase() == ':not(') {
      out.write(':mangayominot(');
      i += 5;
      continue;
    }
    out.write(ch);
    i++;
  }
  return out.toString();
}

List<Element> _selectElements(Node root, String selector) {
  final Element? target = root is Element ? root : (root is Document ? root.documentElement : null);
  if (target != null) {
    try {
      return pseudom.parse(_rewriteNotPseudo(selector)).select(target).toList();
    } on Object {
      // Fall back to standard csslib querySelectorAll below.
    }
  }
  if (root is Document) return root.querySelectorAll(selector);
  if (root is Element) return root.querySelectorAll(selector);
  return const <Element>[];
}

Element? _selectFirstElement(Node root, String selector) {
  final Element? target = root is Element ? root : (root is Document ? root.documentElement : null);
  if (target != null) {
    try {
      return pseudom.parse(_rewriteNotPseudo(selector)).selectFirst(target);
    } on Object {
      // Fall back to standard csslib querySelector below.
    }
  }
  if (root is Document) return root.querySelector(selector);
  if (root is Element) return root.querySelector(selector);
  return null;
}

String _extractImageUrl(Element? el, {required bool preferDataSrc}) {
  if (el == null) return '';
  final order = preferDataSrc
      ? const <String>['data-src', 'data-lazy-src', 'data-original', 'data-cfsrc', 'data-srcset', 'srcset', 'src']
      : const <String>['src', 'data-src', 'data-lazy-src', 'data-original', 'data-cfsrc', 'srcset', 'data-srcset'];
  for (final key in order) {
    final String? value = el.attributes[key]?.trim();
    if (value == null || value.isEmpty || value.startsWith('data:image/')) continue;
    if (key.contains('srcset')) {
      final String first = value.split(',').first.trim().split(RegExp(r'\s+')).first.trim();
      if (first.isNotEmpty) return first;
    }
    return value;
  }
  return el.attributes['src']?.trim() ?? '';
}

/// Per-operation handle table for JS `Document`/`Element` callbacks with an
/// explicit upper bound to prevent unbounded element retention across loops.
final class DomHandleTable {
  DomHandleTable({this.maxHandles = 50000});

  final int maxHandles;
  final Map<int, MElement?> _elements = <int, MElement?>{};
  int _nextKey = 0;

  int store(MElement? element) {
    if (_elements.length >= maxHandles) {
      throw StateError('DOM handle table exceeded limit of $maxHandles elements');
    }
    _nextKey++;
    _elements[_nextKey] = element;
    return _nextKey;
  }

  MElement? get(int key) => _elements[key];

  int get length => _elements.length;

  void clear() {
    _elements.clear();
    _nextKey = 0;
  }
}
