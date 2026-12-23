@TestOn('mac-os')
library;

import 'package:checks/checks.dart';
import 'package:objective_c/objective_c.dart' as objc;
import 'package:swiftsoup/swiftsoup.dart';
import 'package:test/scaffolding.dart';

objc.NSString _ns(String s) => s.toNSString();
String? _str(objc.NSString? ns) => ns?.toDartString();

List<int> _handleList(objc.NSArray arr) => <int>[
  for (var i = 0; i < arr.count; i++) objc.NSNumber.as(arr.objectAtIndex(i)).intValue,
];

void main() {
  // Load the bridge through its native asset (the build hook's CodeAsset)
  // before any ObjC class lookup.
  setUpAll(swiftsoup_init);
  tearDown(SwiftSoupBridge.dispose);

  test('parse, parseFragment, baseUri, and CSS selection across FFI', () {
    final int doc = SwiftSoupBridge.parse(
      _ns('<div id="a"><p class="x">one</p><p class="y">two</p></div>'),
      baseUri: _ns('https://example.com'),
    );
    check(doc).isGreaterThan(0);
    check(_str(SwiftSoupBridge.nodeBaseUri(doc))).equals('https://example.com');

    final int listHandle = SwiftSoupBridge.select(doc, selector: _ns('p'));
    check(SwiftSoupBridge.size(listHandle)).equals(2);
    check(_str(SwiftSoupBridge.text(SwiftSoupBridge.first(listHandle)))).equals('one');
    check(_str(SwiftSoupBridge.text(SwiftSoupBridge.last(listHandle)))).equals('two');
    check(SwiftSoupBridge.get(listHandle, index: 99)).equals(-1);
    check(SwiftSoupBridge.selectFirst(doc, selector: _ns('span'))).equals(-1);
    check(SwiftSoupBridge.size(SwiftSoupBridge.select(doc, selector: _ns('span')))).equals(0);

    final int frag = SwiftSoupBridge.parseFragment(_ns('<div>frag</div>'), baseUri: _ns(''));
    check(frag).isGreaterThan(0);
    check(_str(SwiftSoupBridge.text(SwiftSoupBridge.selectFirst(frag, selector: _ns('div'))))).equals('frag');
  });

  test('attributes, classes, text/html, script data, and baseUri mutation', () {
    final int doc = SwiftSoupBridge.parse(
      _ns('<div id="main" class="foo bar"><a href="/link">hello <b>world</b></a><script>var x = 1;</script></div>'),
      baseUri: _ns('https://example.com'),
    );
    final int div = SwiftSoupBridge.selectFirst(doc, selector: _ns('div'));
    final int a = SwiftSoupBridge.selectFirst(doc, selector: _ns('a'));
    final int script = SwiftSoupBridge.selectFirst(doc, selector: _ns('script'));

    check(_str(SwiftSoupBridge.tagName(div))).equals('div');
    check(_str(SwiftSoupBridge.elementId(div))).equals('main');
    check(_str(SwiftSoupBridge.elementId(a))).isNull();
    check(_str(SwiftSoupBridge.className(div))).equals('foo bar');
    check(SwiftSoupBridge.hasClass(div, name: _ns('foo'))).isTrue();
    SwiftSoupBridge.addClass(div, name: _ns('baz'));
    check(SwiftSoupBridge.hasClass(div, name: _ns('baz'))).isTrue();
    SwiftSoupBridge.removeClass(div, name: _ns('baz'));
    check(SwiftSoupBridge.hasClass(div, name: _ns('baz'))).isFalse();

    check(_str(SwiftSoupBridge.attr(a, key: _ns('href')))).equals('/link');
    check(_str(SwiftSoupBridge.attr(a, key: _ns('missing')))).isNull();
    check(_str(SwiftSoupBridge.nodeAbsUrl(a, key: _ns('href')))).equals('https://example.com/link');
    SwiftSoupBridge.setAttr(a, key: _ns('title'), value: _ns('hi'));
    check(SwiftSoupBridge.hasAttr(a, key: _ns('title'))).isTrue();
    SwiftSoupBridge.removeAttr(a, key: _ns('title'));
    check(SwiftSoupBridge.hasAttr(a, key: _ns('title'))).isFalse();

    check(_str(SwiftSoupBridge.text(a))).equals('hello world');
    check(_str(SwiftSoupBridge.ownText(a))).equals('hello');
    check(_str(SwiftSoupBridge.innerHtml(a))).equals('hello <b>world</b>');
    check(_str(SwiftSoupBridge.outerHtml(a))).equals('<a href="/link">hello <b>world</b></a>');
    check(_str(SwiftSoupBridge.data(script))).equals('var x = 1;');

    SwiftSoupBridge.setHtml(a, html: _ns('<em>new</em>'));
    check(_str(SwiftSoupBridge.innerHtml(a))).equals('<em>new</em>');
    SwiftSoupBridge.setText(a, text: _ns('replaced'));
    check(_str(SwiftSoupBridge.text(a))).equals('replaced');
    SwiftSoupBridge.setNodeBaseUri(div, value: _ns('https://b.com'));
    check(_str(SwiftSoupBridge.nodeBaseUri(div))).equals('https://b.com');
  });

  test('tree navigation, DOM mutation, and node/element creation', () {
    final int doc = SwiftSoupBridge.parse(
      _ns('<ul><li>b</li></ul><div><span>a</span><span>b</span><span>c</span></div>'),
      baseUri: _ns(''),
    );
    final int ul = SwiftSoupBridge.selectFirst(doc, selector: _ns('ul'));
    SwiftSoupBridge.prepend(ul, html: _ns('<li>a</li>'));
    SwiftSoupBridge.append(ul, html: _ns('<li>c</li>'));
    final int items = SwiftSoupBridge.select(ul, selector: _ns('li'));
    check(SwiftSoupBridge.size(items)).equals(3);
    SwiftSoupBridge.remove(SwiftSoupBridge.get(items, index: 1));
    check(SwiftSoupBridge.size(SwiftSoupBridge.select(ul, selector: _ns('li')))).equals(2);

    final int spans = SwiftSoupBridge.select(doc, selector: _ns('span'));
    final int mid = SwiftSoupBridge.get(spans, index: 1);
    check(_str(SwiftSoupBridge.tagName(SwiftSoupBridge.parent(mid)))).equals('div');
    check(SwiftSoupBridge.size(SwiftSoupBridge.children(SwiftSoupBridge.parent(mid)))).equals(3);
    check(_str(SwiftSoupBridge.text(SwiftSoupBridge.prevSibling(mid)))).equals('a');
    check(_str(SwiftSoupBridge.text(SwiftSoupBridge.nextSibling(mid)))).equals('c');
    check(SwiftSoupBridge.size(SwiftSoupBridge.siblings(mid))).equals(2);

    final int createdEl = SwiftSoupBridge.createElement(_ns('section'));
    check(_str(SwiftSoupBridge.tagName(createdEl))).equals('section');
    final objc.NSMutableArray arr = objc.NSMutableArray.new$()
      ..addObject(SwiftSoupBridge.get(spans, index: 0).toNSNumber())
      ..addObject(mid.toNSNumber());
    check(SwiftSoupBridge.size(SwiftSoupBridge.createElements(arr))).equals(2);
  });

  test('node and text-node traversal, mutation, and blank check', () {
    final int doc = SwiftSoupBridge.parse(_ns('<div>  hello  <span>world</span></div>'), baseUri: _ns(''));
    final int div = SwiftSoupBridge.selectFirst(doc, selector: _ns('div'));
    check(_str(SwiftSoupBridge.nodeName(div))).equals('div');
    check(SwiftSoupBridge.childNodeSize(div)).equals(2);
    check(_handleList(SwiftSoupBridge.childNodeHandles(div)).length).equals(2);

    final int textNode = SwiftSoupBridge.childNode(div, index: 0);
    final int span = SwiftSoupBridge.childNode(div, index: 1);
    check(SwiftSoupBridge.isTextNode(textNode)).isTrue();
    check(SwiftSoupBridge.isTextNode(span)).isFalse();
    check(_str(SwiftSoupBridge.nodeName(SwiftSoupBridge.parentNode(span)))).equals('div');
    check(_str(SwiftSoupBridge.nodeOuterHtml(span))).equals('<span>world</span>');
    check(_str(SwiftSoupBridge.textNodeWholeText(textNode))).equals('  hello  ');
    check(_str(SwiftSoupBridge.textNodeText(textNode))).isNotNull().contains('hello');
    check(SwiftSoupBridge.textNodeIsBlank(textNode)).isFalse();
    check(SwiftSoupBridge.textNodeIsBlank(SwiftSoupBridge.createTextNode(_ns('   ')))).isTrue();

    SwiftSoupBridge.setTextNodeText(textNode, text: _ns('changed'));
    check(_str(SwiftSoupBridge.textNodeText(textNode))).equals('changed');
    SwiftSoupBridge.removeNode(textNode);
    check(SwiftSoupBridge.childNodeSize(div)).equals(1);
  });

  test('handle lifecycle (free, releaseAll, dispose) and invalid handle sentinels', () {
    final int doc = SwiftSoupBridge.parse(_ns('<p>x</p>'), baseUri: _ns(''));
    final int p = SwiftSoupBridge.selectFirst(doc, selector: _ns('p'));
    SwiftSoupBridge.free(p);
    check(_str(SwiftSoupBridge.text(p))).isNull();

    SwiftSoupBridge.releaseAll();
    check(_str(SwiftSoupBridge.text(doc))).isNull();

    final int doc2 = SwiftSoupBridge.parse(_ns('<p>y</p>'), baseUri: _ns(''));
    // Handle IDs must never reset/reuse after releaseAll().
    check(doc2).isGreaterThan(p);
    // Global dispose() is a no-op so one session cannot wipe another's handles.
    SwiftSoupBridge.dispose();
    check(_str(SwiftSoupBridge.text(doc2))).equals('y');
    SwiftSoupBridge.free(doc2);
    check(_str(SwiftSoupBridge.text(doc2))).isNull();

    check(SwiftSoupBridge.select(9999, selector: _ns('p'))).equals(-1);
    check(SwiftSoupBridge.selectFirst(9999, selector: _ns('p'))).equals(-1);
    check(_str(SwiftSoupBridge.attr(9999, key: _ns('x')))).isNull();
    check(SwiftSoupBridge.hasAttr(9999, key: _ns('x'))).isFalse();
    check(_str(SwiftSoupBridge.text(9999))).isNull();
    check(SwiftSoupBridge.parent(9999)).equals(-1);
    check(SwiftSoupBridge.size(9999)).equals(-1);
    check(SwiftSoupBridge.childNodeSize(9999)).equals(0);
  });
}
