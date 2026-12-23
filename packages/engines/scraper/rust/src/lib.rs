mod contains_filter;
mod handle_store;
mod mutation;
mod url_resolver;

use contains_filter::ContainsFilter;
use ego_tree::NodeRef;
use handle_store::{
    free_handle, get_node, get_node_list, is_document, release_all, store_document, store_node,
    store_node_list, store_nodes, with_doc_or_node, with_node_doc, NodeEntry,
};
use html5ever::tree_builder::QuirksMode;
use markup5ever::{ns, LocalName, QualName};
use scraper::{Html, Node, Selector};
use std::ffi::{c_char, c_int, CStr, CString};
use std::ptr;

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

pub(crate) fn ffi_guard<T>(default: T, f: impl FnOnce() -> T) -> T {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)).unwrap_or(default)
}

pub(crate) unsafe fn cstr_to_str<'a>(s: *const c_char) -> Option<&'a str> {
    if s.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(s) }.to_str().ok()
}

pub(crate) fn to_cstring(s: &str) -> *mut c_char {
    CString::new(s).map(CString::into_raw).unwrap_or(ptr::null_mut())
}

fn html_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        match c {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            _ => out.push(c),
        }
    }
    out
}

fn node_to_entry(node_ref: &NodeRef<Node>, doc_handle: i64) -> NodeEntry {
    let is_text = matches!(node_ref.value(), Node::Text(_));
    NodeEntry {
        node_id: node_ref.id(),
        doc_handle,
        is_text,
        owns_doc: false,
    }
}

fn collect_normalized_text(node_ref: NodeRef<Node>) -> String {
    let raw: String = node_ref
        .descendants()
        .filter_map(|n| match n.value() {
            Node::Text(t) => Some(t.text.as_ref()),
            _ => None,
        })
        .collect();
    raw.split_whitespace().collect::<Vec<&str>>().join(" ")
}

fn collect_own_text(node_ref: NodeRef<Node>) -> String {
    let raw: String = node_ref
        .children()
        .filter_map(|child| match child.value() {
            Node::Text(t) => Some(t.text.as_ref()),
            _ => None,
        })
        .collect::<Vec<&str>>()
        .join("");
    raw.split_whitespace().collect::<Vec<&str>>().join(" ")
}

fn matches_all_filters(filters: &[ContainsFilter], el: &scraper::ElementRef) -> bool {
    let node_ref: NodeRef<Node> = **el;
    filters
        .iter()
        .all(|f| contains_filter::matches_filter(f, el, &node_ref))
}

fn select_matching_entries(
    handle: i64,
    sel_str: &str,
    first_only: bool,
) -> Option<Vec<NodeEntry>> {
    let (base_sel, filters) = contains_filter::strip_contains(sel_str);
    let base_sel_str = if base_sel.trim().is_empty() {
        "*"
    } else {
        &base_sel
    };
    let sel = Selector::parse(base_sel_str).ok()?;

    with_doc_or_node(
        handle,
        |doc| {
            let iter = doc
                .html()
                .select(&sel)
                .filter(|el| matches_all_filters(&filters, el))
                .map(|el| NodeEntry {
                    node_id: el.id(),
                    doc_handle: handle,
                    is_text: false,
                    owns_doc: false,
                });
            if first_only {
                iter.take(1).collect()
            } else {
                iter.collect()
            }
        },
        |entry, doc| {
            let Some(node_ref) = doc.html().tree.get(entry.node_id) else {
                return Vec::new();
            };
            let Some(el_ref) = scraper::ElementRef::wrap(node_ref) else {
                return Vec::new();
            };
            let mut entries = Vec::new();
            // Jsoup includes the element itself if it matches the selector.
            if sel.matches(&el_ref) && matches_all_filters(&filters, &el_ref) {
                entries.push(NodeEntry {
                    node_id: el_ref.id(),
                    doc_handle: entry.doc_handle,
                    is_text: false,
                    owns_doc: false,
                });
                if first_only {
                    return entries;
                }
            }
            let iter = el_ref
                .select(&sel)
                .filter(|el| matches_all_filters(&filters, el))
                .map(|el| NodeEntry {
                    node_id: el.id(),
                    doc_handle: entry.doc_handle,
                    is_text: false,
                    owns_doc: false,
                });
            if first_only {
                if let Some(first) = iter.into_iter().next() {
                    entries.push(first);
                }
            } else {
                entries.extend(iter);
            }
            entries
        },
    )
}

unsafe fn write_handle_array(
    handles: Option<Vec<i64>>,
    out_handles: *mut *mut i64,
    out_len: *mut c_int,
) {
    if out_handles.is_null() || out_len.is_null() {
        return;
    }
    match handles {
        Some(handles) if !handles.is_empty() => {
            let len = handles.len();
            let mut boxed = handles.into_boxed_slice();
            let ptr = boxed.as_mut_ptr();
            std::mem::forget(boxed);
            unsafe {
                *out_handles = ptr;
                *out_len = len as c_int;
            }
        }
        _ => unsafe {
            *out_handles = ptr::null_mut();
            *out_len = 0;
        },
    }
}

// ---------------------------------------------------------------------------
// String / array freeing
// ---------------------------------------------------------------------------

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_free_string(s: *mut c_char) {
    ffi_guard((), || {
        if !s.is_null() {
            drop(unsafe { CString::from_raw(s) });
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_free_handle_array(arr: *mut i64, len: c_int) {
    ffi_guard((), || {
        if !arr.is_null() && len > 0 {
            let slice_ptr = ptr::slice_from_raw_parts_mut(arr, len as usize);
            drop(unsafe { Box::from_raw(slice_ptr) });
        }
    });
}

// ---------------------------------------------------------------------------
// Parsing
// ---------------------------------------------------------------------------

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_parse(
    html: *const c_char,
    base_uri: *const c_char,
) -> i64 {
    ffi_guard(-1, || {
        let html_str = match unsafe { cstr_to_str(html) } {
            Some(s) => s,
            None => return -1,
        };
        let base = unsafe { cstr_to_str(base_uri) }.unwrap_or("");
        let doc = Html::parse_document(html_str);
        store_document(doc, base.to_owned())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_parse_fragment(
    html: *const c_char,
    base_uri: *const c_char,
) -> i64 {
    ffi_guard(-1, || {
        let html_str = match unsafe { cstr_to_str(html) } {
            Some(s) => s,
            None => return -1,
        };
        let base = unsafe { cstr_to_str(base_uri) }.unwrap_or("");
        let doc = Html::parse_fragment(html_str);
        store_document(doc, base.to_owned())
    })
}

// ---------------------------------------------------------------------------
// CSS Selectors
// ---------------------------------------------------------------------------

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_select(
    handle: i64,
    selector: *const c_char,
) -> i64 {
    ffi_guard(-1, || {
        let sel_str = match unsafe { cstr_to_str(selector) } {
            Some(s) => s,
            None => return -1,
        };
        match select_matching_entries(handle, sel_str, false) {
            Some(entries) => store_node_list(entries),
            None => -1,
        }
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_select_first(
    handle: i64,
    selector: *const c_char,
) -> i64 {
    ffi_guard(-1, || {
        let sel_str = match unsafe { cstr_to_str(selector) } {
            Some(s) => s,
            None => return -1,
        };
        match select_matching_entries(handle, sel_str, true)
            .and_then(|mut entries| entries.pop())
        {
            Some(entry) => store_node(entry),
            None => -1,
        }
    })
}

// ---------------------------------------------------------------------------
// Attributes
// ---------------------------------------------------------------------------

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_attr(
    handle: i64,
    key: *const c_char,
) -> *mut c_char {
    ffi_guard(ptr::null_mut(), || {
        let key_str = match unsafe { cstr_to_str(key) } {
            Some(s) => s,
            None => return ptr::null_mut(),
        };
        // Document handles have no attributes — return null (Dart OO layer maps to "")
        if is_document(handle) {
            return ptr::null_mut();
        }
        with_node_doc(handle, |entry, doc| {
            let node_ref = doc.html().tree.get(entry.node_id)?;
            if let Node::Element(el) = node_ref.value() {
                el.attr(key_str).map(to_cstring)
            } else {
                None
            }
        })
        .flatten()
        .unwrap_or(ptr::null_mut())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_has_attr(
    handle: i64,
    key: *const c_char,
) -> c_int {
    ffi_guard(0, || {
        let key_str = match unsafe { cstr_to_str(key) } {
            Some(s) => s,
            None => return 0,
        };
        with_node_doc(handle, |entry, doc| {
            let node_ref = doc.html().tree.get(entry.node_id)?;
            if let Node::Element(el) = node_ref.value() {
                Some(el.attr(key_str).is_some())
            } else {
                Some(false)
            }
        })
        .flatten()
        .map(|b| b as c_int)
        .unwrap_or(0)
    })
}

// ---------------------------------------------------------------------------
// Text & HTML
// ---------------------------------------------------------------------------

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_text(handle: i64) -> *mut c_char {
    ffi_guard(ptr::null_mut(), || {
        with_doc_or_node(
            handle,
            |doc| Some(to_cstring(&collect_normalized_text(doc.html().tree.root()))),
            |entry, doc| {
                let node_ref = doc.html().tree.get(entry.node_id)?;
                if let Node::Element(_) = node_ref.value() {
                    Some(to_cstring(&collect_normalized_text(node_ref)))
                } else {
                    None
                }
            },
        )
        .flatten()
        .unwrap_or(ptr::null_mut())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_own_text(handle: i64) -> *mut c_char {
    ffi_guard(ptr::null_mut(), || {
        with_doc_or_node(
            handle,
            |doc| Some(to_cstring(&collect_own_text(doc.html().tree.root()))),
            |entry, doc| {
                let node_ref = doc.html().tree.get(entry.node_id)?;
                if let Node::Element(_) = node_ref.value() {
                    Some(to_cstring(&collect_own_text(node_ref)))
                } else {
                    None
                }
            },
        )
        .flatten()
        .unwrap_or(ptr::null_mut())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_inner_html(handle: i64) -> *mut c_char {
    ffi_guard(ptr::null_mut(), || {
        with_doc_or_node(
            handle,
            |doc| Some(to_cstring(&doc.html().html())),
            |entry, doc| {
                let node_ref = doc.html().tree.get(entry.node_id)?;
                let el_ref = scraper::ElementRef::wrap(node_ref)?;
                Some(to_cstring(&el_ref.inner_html()))
            },
        )
        .flatten()
        .unwrap_or(ptr::null_mut())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_outer_html(handle: i64) -> *mut c_char {
    ffi_guard(ptr::null_mut(), || {
        with_doc_or_node(
            handle,
            |doc| Some(to_cstring(&doc.html().html())),
            |entry, doc| {
                let node_ref = doc.html().tree.get(entry.node_id)?;
                let el_ref = scraper::ElementRef::wrap(node_ref)?;
                Some(to_cstring(&el_ref.html()))
            },
        )
        .flatten()
        .unwrap_or(ptr::null_mut())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_tag_name(handle: i64) -> *mut c_char {
    ffi_guard(ptr::null_mut(), || {
        with_doc_or_node(
            handle,
            |_| Some(to_cstring("#root")),
            |entry, doc| {
                let node_ref = doc.html().tree.get(entry.node_id)?;
                if let Node::Element(el) = node_ref.value() {
                    Some(to_cstring(&el.name.local))
                } else {
                    None
                }
            },
        )
        .flatten()
        .unwrap_or(ptr::null_mut())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_id(handle: i64) -> *mut c_char {
    ffi_guard(ptr::null_mut(), || {
        with_node_doc(handle, |entry, doc| {
            let node_ref = doc.html().tree.get(entry.node_id)?;
            if let Node::Element(el) = node_ref.value() {
                el.attr("id").filter(|s| !s.is_empty()).map(to_cstring)
            } else {
                None
            }
        })
        .flatten()
        .unwrap_or(ptr::null_mut())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_class_name(handle: i64) -> *mut c_char {
    ffi_guard(ptr::null_mut(), || {
        with_node_doc(handle, |entry, doc| {
            let node_ref = doc.html().tree.get(entry.node_id)?;
            if let Node::Element(el) = node_ref.value() {
                Some(to_cstring(el.attr("class").unwrap_or("")))
            } else {
                None
            }
        })
        .flatten()
        .unwrap_or(ptr::null_mut())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_has_class(
    handle: i64,
    name: *const c_char,
) -> c_int {
    ffi_guard(0, || {
        let name_str = match unsafe { cstr_to_str(name) } {
            Some(s) => s,
            None => return 0,
        };
        with_node_doc(handle, |entry, doc| {
            let node_ref = doc.html().tree.get(entry.node_id)?;
            if let Node::Element(el) = node_ref.value() {
                Some(el.has_class(name_str, scraper::CaseSensitivity::CaseSensitive) as c_int)
            } else {
                Some(0)
            }
        })
        .flatten()
        .unwrap_or(0)
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_data(handle: i64) -> *mut c_char {
    ffi_guard(ptr::null_mut(), || {
        // Jsoup data() returns content only for DataNode parents (script, style, textarea, title).
        // For all other elements, it returns "".
        with_doc_or_node(
            handle,
            |_| Some(to_cstring("")),
            |entry, doc| {
                let node_ref = doc.html().tree.get(entry.node_id)?;
                if let Node::Element(el) = node_ref.value() {
                    let tag = el.name.local.as_ref();
                    if matches!(tag, "script" | "style" | "textarea" | "title") {
                        let el_ref = scraper::ElementRef::wrap(node_ref)?;
                        let raw: String = el_ref.text().collect();
                        Some(to_cstring(&raw))
                    } else {
                        Some(to_cstring(""))
                    }
                } else {
                    None
                }
            },
        )
        .flatten()
        .unwrap_or(ptr::null_mut())
    })
}

// ---------------------------------------------------------------------------
// Node list operations
// ---------------------------------------------------------------------------

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_list_size(handle: i64) -> c_int {
    ffi_guard(-1, || {
        get_node_list(handle)
            .map(|v| v.len() as c_int)
            .unwrap_or(-1)
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_list_get(handle: i64, index: c_int) -> i64 {
    ffi_guard(-1, || {
        if index < 0 {
            return -1;
        }
        get_node_list(handle)
            .and_then(|v| v.get(index as usize).copied())
            .map(store_node)
            .unwrap_or(-1)
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_list_first(handle: i64) -> i64 {
    ffi_guard(-1, || {
        get_node_list(handle)
            .and_then(|v| v.first().copied())
            .map(store_node)
            .unwrap_or(-1)
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_list_last(handle: i64) -> i64 {
    ffi_guard(-1, || {
        get_node_list(handle)
            .and_then(|v| v.last().copied())
            .map(store_node)
            .unwrap_or(-1)
    })
}

// ---------------------------------------------------------------------------
// Navigation
// ---------------------------------------------------------------------------

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_parent(handle: i64) -> i64 {
    ffi_guard(-1, || {
        let entry = with_node_doc(handle, |entry, doc| {
            let node_ref = doc.html().tree.get(entry.node_id)?;
            let parent = node_ref.parent()?;
            // Skip the implicit root Document node
            if matches!(parent.value(), Node::Document) {
                return None;
            }
            if let Node::Element(_) = parent.value() {
                Some(NodeEntry {
                    node_id: parent.id(),
                    doc_handle: entry.doc_handle,
                    is_text: false,
                    owns_doc: false,
                })
            } else {
                None
            }
        })
        .flatten();
        entry.map(store_node).unwrap_or(-1)
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_children(handle: i64) -> i64 {
    ffi_guard(-1, || {
        let entries = with_doc_or_node(
            handle,
            |doc| {
                Some(
                    doc.html()
                        .tree
                        .root()
                        .children()
                        .filter(|child| matches!(child.value(), Node::Element(_)))
                        .map(|child| NodeEntry {
                            node_id: child.id(),
                            doc_handle: handle,
                            is_text: false,
                            owns_doc: false,
                        })
                        .collect::<Vec<NodeEntry>>(),
                )
            },
            |entry, doc| {
                let node_ref = doc.html().tree.get(entry.node_id)?;
                Some(
                    node_ref
                        .children()
                        .filter(|child| matches!(child.value(), Node::Element(_)))
                        .map(|child| NodeEntry {
                            node_id: child.id(),
                            doc_handle: entry.doc_handle,
                            is_text: false,
                            owns_doc: false,
                        })
                        .collect::<Vec<NodeEntry>>(),
                )
            },
        )
        .flatten();
        entries.map(store_node_list).unwrap_or(-1)
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_next_sibling(handle: i64) -> i64 {
    ffi_guard(-1, || {
        let entry = with_node_doc(handle, |entry, doc| {
            let node_ref = doc.html().tree.get(entry.node_id)?;
            let mut sib = node_ref.next_sibling();
            while let Some(s) = sib {
                if let Node::Element(_) = s.value() {
                    return Some(NodeEntry {
                        node_id: s.id(),
                        doc_handle: entry.doc_handle,
                        is_text: false,
                        owns_doc: false,
                    });
                }
                sib = s.next_sibling();
            }
            None
        })
        .flatten();
        entry.map(store_node).unwrap_or(-1)
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_prev_sibling(handle: i64) -> i64 {
    ffi_guard(-1, || {
        let entry = with_node_doc(handle, |entry, doc| {
            let node_ref = doc.html().tree.get(entry.node_id)?;
            let mut sib = node_ref.prev_sibling();
            while let Some(s) = sib {
                if let Node::Element(_) = s.value() {
                    return Some(NodeEntry {
                        node_id: s.id(),
                        doc_handle: entry.doc_handle,
                        is_text: false,
                        owns_doc: false,
                    });
                }
                sib = s.prev_sibling();
            }
            None
        })
        .flatten();
        entry.map(store_node).unwrap_or(-1)
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_siblings(handle: i64) -> i64 {
    ffi_guard(-1, || {
        let entries = with_node_doc(handle, |entry, doc| {
            let node_ref = doc.html().tree.get(entry.node_id)?;
            let parent = node_ref.parent()?;
            Some(
                parent
                    .children()
                    .filter(|child| {
                        matches!(child.value(), Node::Element(_)) && child.id() != entry.node_id
                    })
                    .map(|child| NodeEntry {
                        node_id: child.id(),
                        doc_handle: entry.doc_handle,
                        is_text: false,
                        owns_doc: false,
                    })
                    .collect::<Vec<NodeEntry>>(),
            )
        })
        .flatten();
        entries.map(store_node_list).unwrap_or(-1)
    })
}

// ---------------------------------------------------------------------------
// Node-level methods
// ---------------------------------------------------------------------------

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_node_name(handle: i64) -> *mut c_char {
    ffi_guard(ptr::null_mut(), || {
        with_doc_or_node(
            handle,
            |_| Some(to_cstring("#root")),
            |entry, doc| {
                let node_ref = doc.html().tree.get(entry.node_id)?;
                Some(match node_ref.value() {
                    Node::Element(el) => to_cstring(&el.name.local),
                    Node::Text(_) => to_cstring("#text"),
                    Node::Comment(_) => to_cstring("#comment"),
                    Node::Document => to_cstring("#document"),
                    _ => to_cstring("#unknown"),
                })
            },
        )
        .flatten()
        .unwrap_or(ptr::null_mut())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_child_node_size(handle: i64) -> c_int {
    ffi_guard(0, || {
        with_doc_or_node(
            handle,
            |doc| Some(doc.html().tree.root().children().count() as c_int),
            |entry, doc| {
                let node_ref = doc.html().tree.get(entry.node_id)?;
                Some(node_ref.children().count() as c_int)
            },
        )
        .flatten()
        .unwrap_or(0)
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_child_node(
    handle: i64,
    index: c_int,
) -> i64 {
    ffi_guard(-1, || {
        if index < 0 {
            return -1;
        }
        let idx = index as usize;
        let entry = with_doc_or_node(
            handle,
            |doc| {
                doc.html()
                    .tree
                    .root()
                    .children()
                    .nth(idx)
                    .map(|child| node_to_entry(&child, handle))
            },
            |entry, doc| {
                let node_ref = doc.html().tree.get(entry.node_id)?;
                node_ref
                    .children()
                    .nth(idx)
                    .map(|child| node_to_entry(&child, entry.doc_handle))
            },
        )
        .flatten();
        entry.map(store_node).unwrap_or(-1)
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_child_node_handles(
    handle: i64,
    out_handles: *mut *mut i64,
    out_len: *mut c_int,
) {
    ffi_guard((), || {
        if out_handles.is_null() || out_len.is_null() {
            return;
        }
        let entries = with_doc_or_node(
            handle,
            |doc| {
                Some(
                    doc.html()
                        .tree
                        .root()
                        .children()
                        .map(|child| node_to_entry(&child, handle))
                        .collect::<Vec<NodeEntry>>(),
                )
            },
            |entry, doc| {
                let node_ref = doc.html().tree.get(entry.node_id)?;
                Some(
                    node_ref
                        .children()
                        .map(|child| node_to_entry(&child, entry.doc_handle))
                        .collect::<Vec<NodeEntry>>(),
                )
            },
        )
        .flatten();

        let handles = entries.map(store_nodes);
        unsafe { write_handle_array(handles, out_handles, out_len) };
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_is_text_node(handle: i64) -> c_int {
    ffi_guard(0, || get_node(handle).map(|e| e.is_text as c_int).unwrap_or(0))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_parent_node(handle: i64) -> i64 {
    ffi_guard(-1, || {
        let entry = with_node_doc(handle, |entry, doc| {
            let node_ref = doc.html().tree.get(entry.node_id)?;
            let parent = node_ref.parent()?;
            if matches!(parent.value(), Node::Document) {
                return None;
            }
            Some(node_to_entry(&parent, entry.doc_handle))
        })
        .flatten();
        entry.map(store_node).unwrap_or(-1)
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_node_outer_html(handle: i64) -> *mut c_char {
    ffi_guard(ptr::null_mut(), || {
        with_doc_or_node(
            handle,
            |doc| Some(to_cstring(&doc.html().html())),
            |entry, doc| {
                let node_ref = doc.html().tree.get(entry.node_id)?;
                Some(match node_ref.value() {
                    Node::Element(_) => {
                        let el_ref = scraper::ElementRef::wrap(node_ref)?;
                        to_cstring(&el_ref.html())
                    }
                    Node::Text(t) => to_cstring(&html_escape(t.text.as_ref())),
                    Node::Comment(c) => to_cstring(&format!("<!--{}-->", c.comment)),
                    _ => to_cstring(""),
                })
            },
        )
        .flatten()
        .unwrap_or(ptr::null_mut())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_text_node_handles(
    handle: i64,
    out_handles: *mut *mut i64,
    out_len: *mut c_int,
) {
    ffi_guard((), || {
        if out_handles.is_null() || out_len.is_null() {
            return;
        }
        let entries = with_doc_or_node(
            handle,
            |doc| {
                Some(
                    doc.html()
                        .tree
                        .root()
                        .children()
                        .filter(|child| matches!(child.value(), Node::Text(_)))
                        .map(|child| NodeEntry {
                            node_id: child.id(),
                            doc_handle: handle,
                            is_text: true,
                            owns_doc: false,
                        })
                        .collect::<Vec<NodeEntry>>(),
                )
            },
            |entry, doc| {
                let node_ref = doc.html().tree.get(entry.node_id)?;
                Some(
                    node_ref
                        .children()
                        .filter(|child| matches!(child.value(), Node::Text(_)))
                        .map(|child| NodeEntry {
                            node_id: child.id(),
                            doc_handle: entry.doc_handle,
                            is_text: true,
                            owns_doc: false,
                        })
                        .collect::<Vec<NodeEntry>>(),
                )
            },
        )
        .flatten();

        let handles = entries.map(store_nodes);
        unsafe { write_handle_array(handles, out_handles, out_len) };
    });
}

// ---------------------------------------------------------------------------
// TextNode-level methods
// ---------------------------------------------------------------------------

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_text_node_text(handle: i64) -> *mut c_char {
    ffi_guard(ptr::null_mut(), || {
        with_node_doc(handle, |entry, doc| {
            let node_ref = doc.html().tree.get(entry.node_id)?;
            if let Node::Text(t) = node_ref.value() {
                let normalized = t.text.split_whitespace().collect::<Vec<&str>>().join(" ");
                Some(to_cstring(&normalized))
            } else {
                None
            }
        })
        .flatten()
        .unwrap_or(ptr::null_mut())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_text_node_whole_text(handle: i64) -> *mut c_char {
    ffi_guard(ptr::null_mut(), || {
        with_node_doc(handle, |entry, doc| {
            let node_ref = doc.html().tree.get(entry.node_id)?;
            if let Node::Text(t) = node_ref.value() {
                Some(to_cstring(t.text.as_ref()))
            } else {
                None
            }
        })
        .flatten()
        .unwrap_or(ptr::null_mut())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_text_node_is_blank(handle: i64) -> c_int {
    ffi_guard(1, || {
        with_node_doc(handle, |entry, doc| {
            let node_ref = doc.html().tree.get(entry.node_id)?;
            if let Node::Text(t) = node_ref.value() {
                Some(t.text.trim().is_empty() as c_int)
            } else {
                Some(1)
            }
        })
        .flatten()
        .unwrap_or(1)
    })
}

// ---------------------------------------------------------------------------
// Element creation
// ---------------------------------------------------------------------------

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_create_element(tag: *const c_char) -> i64 {
    ffi_guard(-1, || {
        let tag_str = match unsafe { cstr_to_str(tag) } {
            Some(s) => s,
            None => return -1,
        };
        // Construct the tree directly to avoid html5ever's implicit wrappers.
        // The element's parent is the Document node, so scraper_parent returns -1.
        let mut tree = ego_tree::Tree::new(Node::Document);
        let el = scraper::node::Element::new(
            QualName::new(None, ns!(html), LocalName::from(tag_str)),
            vec![],
        );
        let el_id = tree.root_mut().append(Node::Element(el)).id();
        let html = Html {
            errors: vec![],
            quirks_mode: QuirksMode::NoQuirks,
            tree,
        };
        let doc_handle = store_document(html, String::new());
        store_node(NodeEntry {
            node_id: el_id,
            doc_handle,
            is_text: false,
            owns_doc: true,
        })
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_create_text_node(text: *const c_char) -> i64 {
    ffi_guard(-1, || {
        let text_str = match unsafe { cstr_to_str(text) } {
            Some(s) => s,
            None => return -1,
        };
        // Construct the tree directly to avoid html5ever's implicit wrappers.
        let mut tree = ego_tree::Tree::new(Node::Document);
        let text_node = Node::Text(scraper::node::Text {
            text: text_str.into(),
        });
        let text_id = tree.root_mut().append(text_node).id();
        let html = Html {
            errors: vec![],
            quirks_mode: QuirksMode::NoQuirks,
            tree,
        };
        let doc_handle = store_document(html, String::new());
        store_node(NodeEntry {
            node_id: text_id,
            doc_handle,
            is_text: true,
            owns_doc: true,
        })
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_create_elements(
    element_handles: *const i64,
    count: c_int,
) -> i64 {
    ffi_guard(-1, || {
        if element_handles.is_null() || count <= 0 {
            return store_node_list(Vec::new());
        }
        let handles = unsafe { std::slice::from_raw_parts(element_handles, count as usize) };
        let entries: Vec<NodeEntry> = handles.iter().filter_map(|&h| get_node(h)).collect();
        store_node_list(entries)
    })
}

// ---------------------------------------------------------------------------
// Lifecycle
// ---------------------------------------------------------------------------

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_free(handle: i64) {
    ffi_guard((), || {
        free_handle(handle);
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_release_all() {
    ffi_guard((), || {
        release_all();
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_dispose() {
    // Kept as a no-op for ABI compatibility: the handle store is process-global,
    // so disposing one session must not wipe handles owned by unrelated isolates.
    // Callers release their own handles via `scraper_free`.
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;
    use std::thread;

    unsafe fn take_string(ptr: *mut c_char) -> Option<String> {
        if ptr.is_null() {
            return None;
        }
        let s = unsafe { CStr::from_ptr(ptr) }.to_str().ok()?.to_owned();
        unsafe { scraper_free_string(ptr) };
        Some(s)
    }

    #[test]
    fn null_pointers_and_negative_lengths_are_safe() {
        unsafe {
            assert_eq!(scraper_parse(ptr::null(), ptr::null()), -1);
            assert_eq!(scraper_parse_fragment(ptr::null(), ptr::null()), -1);
            assert_eq!(scraper_select(1, ptr::null()), -1);
            assert_eq!(scraper_select_first(1, ptr::null()), -1);

            scraper_free_string(ptr::null_mut());
            scraper_free_handle_array(ptr::null_mut(), -1);
            scraper_free_handle_array(ptr::null_mut(), 0);
            let mut dummy: i64 = 42;
            scraper_free_handle_array(&mut dummy as *mut i64, -5);
            scraper_free_handle_array(&mut dummy as *mut i64, 0);

            let html = CString::new("<div>hi</div>").unwrap();
            let base = CString::new("").unwrap();
            let doc = scraper_parse_fragment(html.as_ptr(), base.as_ptr());
            assert!(doc > 0);

            // Null out_handles / out_len must not crash or dereference null.
            let mut out_handles: *mut i64 = ptr::null_mut();
            let mut out_len: c_int = 99;
            scraper_child_node_handles(doc, ptr::null_mut(), &mut out_len);
            scraper_child_node_handles(doc, &mut out_handles, ptr::null_mut());
            scraper_text_node_handles(doc, ptr::null_mut(), &mut out_len);
            scraper_text_node_handles(doc, &mut out_handles, ptr::null_mut());

            // Negative indices must return -1.
            let sel = CString::new("div").unwrap();
            let list = scraper_select(doc, sel.as_ptr());
            assert_eq!(scraper_list_get(list, -1), -1);
            assert_eq!(scraper_child_node(doc, -1), -1);

            // Empty handle arrays must return a null pointer and length 0 (not dangling).
            let div = scraper_select_first(doc, sel.as_ptr());
            let empty_html = CString::new("<span></span>").unwrap();
            let empty_doc = scraper_parse_fragment(empty_html.as_ptr(), base.as_ptr());
            let span_sel = CString::new("span").unwrap();
            let span = scraper_select_first(empty_doc, span_sel.as_ptr());
            out_handles = &mut dummy as *mut i64;
            out_len = 99;
            scraper_child_node_handles(span, &mut out_handles, &mut out_len);
            assert!(out_handles.is_null());
            assert_eq!(out_len, 0);

            out_handles = &mut dummy as *mut i64;
            out_len = 99;
            scraper_text_node_handles(span, &mut out_handles, &mut out_len);
            assert!(out_handles.is_null());
            assert_eq!(out_len, 0);

            scraper_free(div);
            scraper_free(list);
            scraper_free(doc);
            scraper_free(span);
            scraper_free(empty_doc);
        }
    }

    #[test]
    fn empty_document_text_does_not_panic() {
        unsafe {
            let empty = CString::new("").unwrap();
            let doc = scraper_parse_fragment(empty.as_ptr(), empty.as_ptr());
            assert!(doc > 0);
            assert_eq!(take_string(scraper_text(doc)).as_deref(), Some(""));
            assert_eq!(take_string(scraper_own_text(doc)).as_deref(), Some(""));
            assert_eq!(
                take_string(scraper_inner_html(doc)).as_deref(),
                Some("<html></html>")
            );
            assert_eq!(
                take_string(scraper_outer_html(doc)).as_deref(),
                Some("<html></html>")
            );
            assert_eq!(
                take_string(scraper_node_outer_html(doc)).as_deref(),
                Some("<html></html>")
            );
            scraper_free(doc);

            // Also verify a truly element-less document tree (where Html::root_element() would panic).
            let raw_doc = store_document(
                Html {
                    errors: vec![],
                    quirks_mode: QuirksMode::NoQuirks,
                    tree: ego_tree::Tree::new(Node::Document),
                },
                String::new(),
            );
            assert_eq!(take_string(scraper_text(raw_doc)).as_deref(), Some(""));
            assert_eq!(take_string(scraper_own_text(raw_doc)).as_deref(), Some(""));
            assert_eq!(take_string(scraper_inner_html(raw_doc)).as_deref(), Some(""));
            assert_eq!(take_string(scraper_outer_html(raw_doc)).as_deref(), Some(""));
            assert_eq!(
                take_string(scraper_node_outer_html(raw_doc)).as_deref(),
                Some("")
            );
            scraper_free(raw_doc);
        }
    }

    #[test]
    fn document_handles_support_html_text_children_and_text_nodes() {
        unsafe {
            let html = CString::new("hello <b>world</b> tail").unwrap();
            let base = CString::new("").unwrap();
            let doc = scraper_parse_fragment(html.as_ptr(), base.as_ptr());
            assert!(doc > 0);

            assert_eq!(
                take_string(scraper_text(doc)).as_deref(),
                Some("hello world tail")
            );
            // html5ever wraps fragment content under an implicit <html> element.
            assert_eq!(take_string(scraper_own_text(doc)).as_deref(), Some(""));
            assert_eq!(
                take_string(scraper_inner_html(doc)).as_deref(),
                Some("<html>hello <b>world</b> tail</html>")
            );
            assert_eq!(
                take_string(scraper_outer_html(doc)).as_deref(),
                Some("<html>hello <b>world</b> tail</html>")
            );
            assert_eq!(
                take_string(scraper_node_outer_html(doc)).as_deref(),
                Some("<html>hello <b>world</b> tail</html>")
            );

            let children = scraper_children(doc);
            assert_eq!(scraper_list_size(children), 1);
            let first_child = scraper_list_first(children);
            assert_eq!(take_string(scraper_tag_name(first_child)).as_deref(), Some("html"));

            // Also verify direct text node children on a document handle.
            let mut tree = ego_tree::Tree::new(Node::Document);
            tree.root_mut().append(Node::Text(scraper::node::Text {
                text: "alpha".into(),
            }));
            tree.root_mut().append(Node::Text(scraper::node::Text {
                text: "beta".into(),
            }));
            let text_doc = store_document(
                Html {
                    errors: vec![],
                    quirks_mode: QuirksMode::NoQuirks,
                    tree,
                },
                String::new(),
            );
            assert_eq!(
                take_string(scraper_own_text(text_doc)).as_deref(),
                Some("alphabeta")
            );

            let mut text_ptr: *mut i64 = ptr::null_mut();
            let mut text_len: c_int = 0;
            scraper_text_node_handles(text_doc, &mut text_ptr, &mut text_len);
            assert_eq!(text_len, 2);
            assert!(!text_ptr.is_null());
            let handles = std::slice::from_raw_parts(text_ptr, text_len as usize).to_vec();
            scraper_free_handle_array(text_ptr, text_len);
            assert_eq!(
                take_string(scraper_text_node_text(handles[0])).as_deref(),
                Some("alpha")
            );
            assert_eq!(
                take_string(scraper_text_node_text(handles[1])).as_deref(),
                Some("beta")
            );

            for h in handles {
                scraper_free(h);
            }
            scraper_free(text_doc);
            scraper_free(first_child);
            scraper_free(children);
            scraper_free(doc);
        }
    }

    #[test]
    fn contains_data_only_matches_data_elements_and_matches_regex_works() {
        unsafe {
            let html = CString::new(
                "<div>secret</div><script>const secret = 1;</script><p>item-42</p>",
            )
            .unwrap();
            let base = CString::new("").unwrap();
            let doc = scraper_parse_fragment(html.as_ptr(), base.as_ptr());

            let data_sel = CString::new(":containsData(secret)").unwrap();
            let data_list = scraper_select(doc, data_sel.as_ptr());
            assert_eq!(scraper_list_size(data_list), 1);
            let matched = scraper_list_first(data_list);
            assert_eq!(take_string(scraper_tag_name(matched)).as_deref(), Some("script"));

            let re_sel = CString::new("p:matches(^item-\\d+$)").unwrap();
            let re_hit = scraper_select_first(doc, re_sel.as_ptr());
            assert!(re_hit > 0);
            assert_eq!(take_string(scraper_text(re_hit)).as_deref(), Some("item-42"));

            scraper_free(re_hit);
            scraper_free(matched);
            scraper_free(data_list);
            scraper_free(doc);
        }
    }

    #[test]
    fn handles_work_across_threads_and_dispose_does_not_wipe_other_threads() {
        let doc = thread::spawn(|| unsafe {
            let html = CString::new("<p id=\"msg\">cross-thread</p>").unwrap();
            let base = CString::new("https://example.com").unwrap();
            scraper_parse(html.as_ptr(), base.as_ptr())
        })
        .join()
        .unwrap();
        assert!(doc > 0);

        // Another thread calling scraper_dispose must not wipe `doc`.
        thread::spawn(|| unsafe {
            scraper_dispose();
        })
        .join()
        .unwrap();

        // Reading from a different thread must succeed.
        let text = thread::spawn(move || unsafe {
            let sel = CString::new("#msg").unwrap();
            let el = scraper_select_first(doc, sel.as_ptr());
            assert!(el > 0);
            let txt = take_string(scraper_text(el));
            scraper_free(el);
            txt
        })
        .join()
        .unwrap();
        assert_eq!(text.as_deref(), Some("cross-thread"));

        // Concurrent threads creating, querying, and freeing handles must not race.
        let workers: Vec<_> = (0..8)
            .map(|i| {
                thread::spawn(move || unsafe {
                    let html = CString::new(format!("<span>worker-{i}</span>")).unwrap();
                    let base = CString::new("").unwrap();
                    let d = scraper_parse_fragment(html.as_ptr(), base.as_ptr());
                    let sel = CString::new("span").unwrap();
                    let s = scraper_select_first(d, sel.as_ptr());
                    let txt = take_string(scraper_text(s));
                    assert_eq!(txt.as_deref(), Some(format!("worker-{i}").as_str()));
                    scraper_free(s);
                    scraper_free(d);
                })
            })
            .collect();
        for w in workers {
            w.join().unwrap();
        }

        unsafe {
            scraper_free(doc);
        }
    }

    #[test]
    fn deeply_nested_html_mutation_does_not_stack_overflow() {
        // Run on a thread with a modest stack to ensure iterative traversal
        // cannot trigger a native stack overflow even on 5,000 nested elements.
        let handle = thread::Builder::new()
            .stack_size(1024 * 1024)
            .spawn(|| unsafe {
                let base = CString::new("").unwrap();
                let root_html = CString::new("<section id=\"root\"><p>anchor</p></section>").unwrap();
                let doc = scraper_parse_fragment(root_html.as_ptr(), base.as_ptr());
                assert!(doc > 0);
                let sel = CString::new("#root").unwrap();
                let root = scraper_select_first(doc, sel.as_ptr());
                assert!(root > 0);

                let deep = format!(
                    "{}leaf{}",
                    "<div>".repeat(5000),
                    "</div>".repeat(5000),
                );
                let deep_c = CString::new(deep).unwrap();

                // Exercise append, prepend, and set_html on 5,000 nested divs.
                mutation::scraper_append(root, deep_c.as_ptr());
                mutation::scraper_prepend(root, deep_c.as_ptr());
                mutation::scraper_set_html(root, deep_c.as_ptr());

                let inner = take_string(scraper_inner_html(root)).unwrap();
                assert!(inner.starts_with("<div>"));
                // Verify nesting depth is bounded by MAX_DOM_DEPTH rather than 5,000.
                let open_divs = inner.matches("<div>").count();
                assert!(open_divs > 0 && open_divs <= 513);

                scraper_free(root);
                scraper_free(doc);
            })
            .unwrap();
        handle.join().unwrap();
    }

    #[test]
    fn synthetic_node_free_releases_doc_and_prunes_node_lists() {
        unsafe {
            let tag = CString::new("div").unwrap();
            let synth_el = scraper_create_element(tag.as_ptr());
            assert!(synth_el > 0);
            let synth_doc = handle_store::get_node(synth_el).unwrap().doc_handle;
            assert!(handle_store::contains_document(synth_doc));

            // Append a child inside the synthetic element and get a handle to it.
            let child_html = CString::new("<span>nested</span>").unwrap();
            mutation::scraper_append(synth_el, child_html.as_ptr());
            let span_sel = CString::new("span").unwrap();
            let child_handle = scraper_select_first(synth_el, span_sel.as_ptr());
            assert!(child_handle > 0);

            // Create a real document for a mixed list and an unrelated empty list.
            let real_html = CString::new("<p>keep</p>").unwrap();
            let empty = CString::new("").unwrap();
            let real_doc = scraper_parse_fragment(real_html.as_ptr(), empty.as_ptr());
            let p_sel = CString::new("p").unwrap();
            let real_p = scraper_select_first(real_doc, p_sel.as_ptr());
            let missing_sel = CString::new("article").unwrap();
            let unrelated_empty = scraper_select(real_doc, missing_sel.as_ptr());
            assert_eq!(scraper_list_size(unrelated_empty), 0);

            // Node list containing only the synthetic element.
            let synth_only_list = scraper_create_elements(&synth_el as *const i64, 1);
            assert!(handle_store::contains_node_list(synth_only_list));

            // Mixed list containing both the real element and the synthetic element.
            let mixed_handles = [real_p, synth_el];
            let mixed_list = scraper_create_elements(mixed_handles.as_ptr(), 2);
            assert_eq!(scraper_list_size(mixed_list), 2);

            // Freeing a borrowed handle obtained from a node list must NOT destroy the synthetic doc.
            let borrowed = scraper_list_get(synth_only_list, 0);
            assert!(borrowed > 0);
            scraper_free(borrowed);
            assert!(handle_store::contains_document(synth_doc));

            // Freeing the owning synthetic element must free its synthetic DocEntry,
            // derived child nodes, and prune node lists referencing that document.
            scraper_free(synth_el);
            assert!(!handle_store::contains_document(synth_doc));
            assert!(handle_store::get_node(child_handle).is_none());
            assert!(!handle_store::contains_node_list(synth_only_list));
            assert_eq!(scraper_list_size(mixed_list), 1);
            assert_eq!(scraper_list_size(unrelated_empty), 0);

            // Also verify synthetic text nodes free their backing DocEntry.
            let txt = CString::new("hello").unwrap();
            let synth_text = scraper_create_text_node(txt.as_ptr());
            assert!(synth_text > 0);
            let text_doc = handle_store::get_node(synth_text).unwrap().doc_handle;
            assert!(handle_store::contains_document(text_doc));
            scraper_free(synth_text);
            assert!(!handle_store::contains_document(text_doc));

            scraper_free(mixed_list);
            scraper_free(unrelated_empty);
            scraper_free(real_p);
            scraper_free(real_doc);
        }
    }
}
