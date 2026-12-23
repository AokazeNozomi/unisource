@TestOn('vm')
library;

import 'package:checks/checks.dart';
import 'package:jsoup/jsoup.dart';
import 'package:test/scaffolding.dart';

void main() {
  group('Jsoup native FFI seam (Rust scraper / SwiftSoup)', () {
    late Jsoup jsoup;

    setUp(() => jsoup = Jsoup());
    tearDown(() => jsoup.dispose());

    test('parses HTML5 documents, recovers malformed tags, and queries CSS selectors', () {
      final Document doc = jsoup.parse(
        '''
        <html>
          <body>
            <div id="catalog" class="grid main">
              <article data-id="101"><a href="/manga/101">One Piece</a><span class="badge">Ongoing</span></article>
              <article data-id="102"><a href="/manga/102">Berserk</a><span class="badge">Hiatus</span></article>
              <p>Unclosed paragraph<b>bold text
            </div>
          </body>
        </html>
        ''',
        baseUri: 'https://reader.example.com/list/',
      );

      final Elements articles = doc.select('#catalog > article[data-id]');
      check(articles.length).equals(2);
      check(articles[0].attr('data-id')).equals('101');
      check(articles[1].selectFirst('a')?.text).equals('Berserk');

      final Element? firstLink = doc.selectFirst('article:nth-child(1) a');
      check(firstLink).isNotNull();
      check(firstLink!.attr('href')).equals('/manga/101');
      check(firstLink.absUrl('href')).equals('https://reader.example.com/manga/101');
      check(doc.select('article:not([data-id="101"])').length).equals(1);

      final Element? p = doc.selectFirst('p');
      check(p).isNotNull();
      check(p!.text).equals('Unclosed paragraphbold text');
      check(p.selectFirst('b')?.text).equals('bold text');

      // Invalid CSS selectors across FFI must not crash and return an empty selection.
      check(doc.select('[[[invalid').length).equals(0);
      check(doc.selectFirst('[[[invalid')).isNull();
    });

    test('handles UTF-8, HTML entities, attributes, ownText, and DOM traversal/mutation', () {
      final Document doc = jsoup.parse(
        '<div id="root" class="a b">Hello &amp; <b>日本語 🔥</b><span>tail</span></div>',
      );
      final Element root = doc.selectFirst('#root')!;

      check(root.tagName).equals('div');
      check(root.id).equals('root');
      check(root.hasClass('a')).isTrue();
      check(root.ownText).equals('Hello &');
      check(root.text).equals('Hello & 日本語 🔥tail');

      root.setAttr('data-lang', 'ja');
      check(root.hasAttr('data-lang')).isTrue();
      check(root.attr('data-lang')).equals('ja');
      root.removeAttr('data-lang');
      check(root.hasAttr('data-lang')).isFalse();

      final Element bold = doc.selectFirst('b')!;
      check(bold.parent?.id).equals('root');
      check(bold.nextElementSibling?.tagName).equals('span');
      bold.remove();
      check(doc.selectFirst('b')).isNull();
      check(root.text).equals('Hello & tail');
    });

    test('parseFragment and repeated parse/dispose cycles keep FFI handles clean', () {
      for (var i = 0; i < 25; i++) {
        final local = Jsoup();
        final Document frag = local.parseFragment('<li>item-$i</li><li>extra</li>');
        check(frag.select('li').length).equals(2);
        check(frag.selectFirst('li')?.text).equals('item-$i');
        local.dispose();
      }
    });

    test('disposing one Jsoup instance does not invalidate another instance handles', () {
      final Document docA = jsoup.parse('<p id="keep">still-alive</p>', baseUri: 'https://a.example');
      final Element createdA = jsoup.element('section')..text = 'owned-by-a';
      final TextNode textA = jsoup.textNode('text-a');
      final other = Jsoup();
      final Document docB = other.parse('<p>temporary</p>');
      final Elements listB = docB.select('p');
      final Element createdB = other.element('div')..text = 'owned-by-b';
      check(listB.length).equals(1);
      check(createdB.text).equals('owned-by-b');

      other.dispose();

      // Instance A remains completely intact (documents, created elements, text nodes).
      check(docA.selectFirst('#keep')?.text).equals('still-alive');
      check(docA.html).contains('still-alive');
      check(docA.outerHtml).contains('still-alive');
      check(createdA.text).equals('owned-by-a');
      check(textA.text).equals('text-a');

      // Freed handles from instance B are invalidated without clobbering A.
      check(listB.length).equals(0);
      check(listB.isEmpty).isTrue();
      check(listB.baseUri).equals('');
      check(createdB.text).equals('');

      // Creating a third instance after disposing B never collides with A's handles.
      final third = Jsoup();
      try {
        final Document docC = third.parse('<p id="c">fresh</p>');
        check(docC.selectFirst('#c')?.text).equals('fresh');
        check(docA.selectFirst('#keep')?.text).equals('still-alive');
      } finally {
        third.dispose();
      }
    });
  });
}
