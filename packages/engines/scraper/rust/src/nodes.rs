//! DOM navigation, node/text-node queries, and synthetic node creation FFI exports.

use ego_tree::NodeRef;
use html5ever::tree_builder::QuirksMode;
use markup5ever::{ns, LocalName, QualName};
use scraper::{Html, Node};
use std::ffi::{c_char, c_int};
use std::ptr;

use crate::handle_store::{
    get_node, store_document, store_node, store_node_list, store_nodes, with_doc_or_node,
    with_node_doc, NodeEntry,
};
use crate::{cstr_to_str, ffi_guard, to_cstring};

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
pub unsafe extern "C" fn scraper_child_node(handle: i64, index: c_int) -> i64 {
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
