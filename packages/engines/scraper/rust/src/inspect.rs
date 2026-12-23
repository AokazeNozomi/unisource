//! Element attribute, text, HTML, class, and data inspection FFI exports.

use ego_tree::NodeRef;
use scraper::Node;
use std::ffi::{c_char, c_int};
use std::ptr;

use crate::handle_store::{is_document, with_doc_or_node, with_node_doc};
use crate::{cstr_to_str, ffi_guard, to_cstring};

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

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_attr(handle: i64, key: *const c_char) -> *mut c_char {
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
pub unsafe extern "C" fn scraper_has_attr(handle: i64, key: *const c_char) -> c_int {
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
pub unsafe extern "C" fn scraper_has_class(handle: i64, name: *const c_char) -> c_int {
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
