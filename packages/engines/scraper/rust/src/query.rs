//! CSS selector execution and node-list FFI exports.

use ego_tree::NodeRef;
use scraper::{Node, Selector};
use std::ffi::{c_char, c_int};

use crate::contains_filter::{self, ContainsFilter};
use crate::handle_store::{
    get_node_list, store_node, store_node_list, with_doc_or_node, NodeEntry,
};
use crate::{cstr_to_str, ffi_guard};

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

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_select(handle: i64, selector: *const c_char) -> i64 {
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
pub unsafe extern "C" fn scraper_select_first(handle: i64, selector: *const c_char) -> i64 {
    ffi_guard(-1, || {
        let sel_str = match unsafe { cstr_to_str(selector) } {
            Some(s) => s,
            None => return -1,
        };
        match select_matching_entries(handle, sel_str, true).and_then(|mut entries| entries.pop()) {
            Some(entry) => store_node(entry),
            None => -1,
        }
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_list_size(handle: i64) -> c_int {
    ffi_guard(-1, || {
        get_node_list(handle).map(|v| v.len() as c_int).unwrap_or(-1)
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
