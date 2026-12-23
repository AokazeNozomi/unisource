import 'dart:ffi';

import 'package:ffi/ffi.dart';
import 'package:jsoup/src/html_parser.dart';
import 'package:scraper/scraper.dart';

/// Rust scraper-backed [NativeHtmlParser].
///
/// Uses html5ever (Servo) for parsing and CSS selector evaluation via a
/// compiled Rust `scraper_bridge` dynamic library loaded as a CodeAsset.
class ScraperParser implements NativeHtmlParser {
  final Set<int> _ownedHandles = <int>{};

  int _track(int handle) {
    if (handle >= 0) _ownedHandles.add(handle);
    return handle;
  }

  List<int> _trackAll(List<int> handles) {
    for (final handle in handles) {
      if (handle >= 0) _ownedHandles.add(handle);
    }
    return handles;
  }

  // -- String helpers --

  static Pointer<Char> _toNative(String s, Arena arena) => s.toNativeUtf8(allocator: arena).cast<Char>();

  static String? _readAndFree(Pointer<Char> ptr) {
    if (ptr == nullptr) return null;
    try {
      return ptr.cast<Utf8>().toDartString();
    } finally {
      scraper_free_string(ptr);
    }
  }

  List<int> _readHandleArray(
    void Function(Pointer<Pointer<Int64>> outHandles, Pointer<Int> outLen) fetch,
  ) {
    return using((Arena arena) {
      final Pointer<Pointer<Int64>> outHandles = arena<Pointer<Int64>>();
      final Pointer<Int> outLen = arena<Int>();
      fetch(outHandles, outLen);
      final int len = outLen.value;
      final Pointer<Int64> arr = outHandles.value;
      if (arr == nullptr || len <= 0) {
        return const <int>[];
      }
      try {
        return _trackAll(<int>[for (var i = 0; i < len; i++) arr[i]]);
      } finally {
        scraper_free_handle_array(arr, len);
      }
    });
  }

  // -- Parsing --

  @override
  int parse(String html, {String baseUri = ''}) => _track(
    using(
      (Arena arena) => scraper_parse(_toNative(html, arena), _toNative(baseUri, arena)),
    ),
  );

  @override
  int parseFragment(String html, {String baseUri = ''}) => _track(
    using(
      (Arena arena) => scraper_parse_fragment(_toNative(html, arena), _toNative(baseUri, arena)),
    ),
  );

  // -- CSS Selectors --

  @override
  int select(int handle, String selector) => _track(
    using((Arena arena) => scraper_select(handle, _toNative(selector, arena))),
  );

  @override
  int selectFirst(int handle, String selector) => _track(
    using((Arena arena) => scraper_select_first(handle, _toNative(selector, arena))),
  );

  // -- Attributes --

  @override
  String? attr(int handle, String key) => using(
    (Arena arena) => _readAndFree(scraper_attr(handle, _toNative(key, arena))),
  );

  @override
  bool hasAttr(int handle, String key) => using(
    (Arena arena) => scraper_has_attr(handle, _toNative(key, arena)) != 0,
  );

  // -- Text & HTML --

  @override
  String? text(int handle) => _readAndFree(scraper_text(handle));

  @override
  String? ownText(int handle) => _readAndFree(scraper_own_text(handle));

  @override
  String? innerHtml(int handle) => _readAndFree(scraper_inner_html(handle));

  @override
  String? outerHtml(int handle) => _readAndFree(scraper_outer_html(handle));

  @override
  String? tagName(int handle) => _readAndFree(scraper_tag_name(handle));

  @override
  String? id(int handle) => _readAndFree(scraper_id(handle));

  @override
  String? className(int handle) => _readAndFree(scraper_class_name(handle));

  @override
  bool hasClass(int handle, String name) => using(
    (Arena arena) => scraper_has_class(handle, _toNative(name, arena)) != 0,
  );

  @override
  String? data(int handle) => _readAndFree(scraper_data(handle));

  // -- Node list operations --

  @override
  int size(int handle) => scraper_list_size(handle);

  @override
  int get(int handle, int index) => _track(scraper_list_get(handle, index));

  @override
  int first(int handle) => _track(scraper_list_first(handle));

  @override
  int last(int handle) => _track(scraper_list_last(handle));

  // -- Navigation --

  @override
  int parent(int handle) => _track(scraper_parent(handle));

  @override
  int children(int handle) => _track(scraper_children(handle));

  @override
  int nextSibling(int handle) => _track(scraper_next_sibling(handle));

  @override
  int prevSibling(int handle) => _track(scraper_prev_sibling(handle));

  @override
  int siblings(int handle) => _track(scraper_siblings(handle));

  // -- Mutation --

  @override
  void setText(int handle, String text) => using(
    (Arena arena) => scraper_set_text(handle, _toNative(text, arena)),
  );

  @override
  void setHtml(int handle, String html) => using(
    (Arena arena) => scraper_set_html(handle, _toNative(html, arena)),
  );

  @override
  void remove(int handle) => scraper_remove_element(handle);

  @override
  void prepend(int handle, String html) => using(
    (Arena arena) => scraper_prepend(handle, _toNative(html, arena)),
  );

  @override
  void append(int handle, String html) => using(
    (Arena arena) => scraper_append(handle, _toNative(html, arena)),
  );

  @override
  void setAttr(int handle, String key, String value) => using(
    (Arena arena) => scraper_set_attr(handle, _toNative(key, arena), _toNative(value, arena)),
  );

  @override
  void removeAttr(int handle, String key) => using(
    (Arena arena) => scraper_remove_attr(handle, _toNative(key, arena)),
  );

  @override
  void addClass(int handle, String name) => using(
    (Arena arena) => scraper_add_class(handle, _toNative(name, arena)),
  );

  @override
  void removeClass(int handle, String name) => using(
    (Arena arena) => scraper_remove_class(handle, _toNative(name, arena)),
  );

  // -- Base URI --

  @override
  String? nodeBaseUri(int handle) => _readAndFree(scraper_node_base_uri(handle));

  @override
  String? nodeAbsUrl(int handle, String key) => using(
    (Arena arena) => _readAndFree(scraper_node_abs_url(handle, _toNative(key, arena))),
  );

  @override
  void setNodeBaseUri(int handle, String value) => using(
    (Arena arena) => scraper_set_node_base_uri(handle, _toNative(value, arena)),
  );

  // -- Element/TextNode creation --

  @override
  int createElement(String tag) => _track(
    using((Arena arena) => scraper_create_element(_toNative(tag, arena))),
  );

  @override
  int createTextNode(String text) => _track(
    using((Arena arena) => scraper_create_text_node(_toNative(text, arena))),
  );

  @override
  int createElements(List<int> elementHandles) {
    if (elementHandles.isEmpty) {
      return _track(scraper_create_elements(nullptr, 0));
    }
    return _track(
      using((Arena arena) {
        final Pointer<Int64> arr = arena<Int64>(elementHandles.length);
        for (var i = 0; i < elementHandles.length; i++) {
          arr[i] = elementHandles[i];
        }
        return scraper_create_elements(arr, elementHandles.length);
      }),
    );
  }

  // -- Node-level methods --

  @override
  String? nodeName(int handle) => _readAndFree(scraper_node_name(handle));

  @override
  int childNodeSize(int handle) => scraper_child_node_size(handle);

  @override
  int childNode(int handle, int index) => _track(scraper_child_node(handle, index));

  @override
  List<int> childNodeHandles(int handle) => _readHandleArray(
    (Pointer<Pointer<Int64>> outHandles, Pointer<Int> outLen) => scraper_child_node_handles(handle, outHandles, outLen),
  );

  @override
  bool isTextNode(int handle) => scraper_is_text_node(handle) != 0;

  @override
  int parentNode(int handle) => _track(scraper_parent_node(handle));

  @override
  String? nodeOuterHtml(int handle) => _readAndFree(scraper_node_outer_html(handle));

  @override
  void removeNode(int handle) => scraper_remove_node(handle);

  // -- Element-level --

  @override
  List<int> textNodeHandles(int handle) => _readHandleArray(
    (Pointer<Pointer<Int64>> outHandles, Pointer<Int> outLen) => scraper_text_node_handles(handle, outHandles, outLen),
  );

  // -- TextNode-level --

  @override
  String? textNodeText(int handle) => _readAndFree(scraper_text_node_text(handle));

  @override
  void setTextNodeText(int handle, String text) => using(
    (Arena arena) => scraper_set_text_node_text(handle, _toNative(text, arena)),
  );

  @override
  String? textNodeWholeText(int handle) => _readAndFree(scraper_text_node_whole_text(handle));

  @override
  bool textNodeIsBlank(int handle) => scraper_text_node_is_blank(handle) != 0;

  // -- Lifecycle --

  @override
  void free(int handle) {
    _ownedHandles.remove(handle);
    scraper_free(handle);
  }

  @override
  void releaseAll() {
    for (final int handle in _ownedHandles) {
      scraper_free(handle);
    }
    _ownedHandles.clear();
  }

  @override
  void dispose() => releaseAll();
}
