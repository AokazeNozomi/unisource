mod contains_filter;
mod handle_store;
mod inspect;
mod mutation;
mod nodes;
mod query;
mod url_resolver;

use handle_store::{free_handle, release_all, store_document};
use scraper::Html;
use std::ffi::{c_char, c_int, CStr, CString};
use std::ptr;

// Re-export C ABI entry points so symbols remain visible to cbindgen/cdylib tests.
pub use inspect::*;
pub use nodes::*;
pub use query::*;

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
pub unsafe extern "C" fn scraper_parse(html: *const c_char, base_uri: *const c_char) -> i64 {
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
    use html5ever::tree_builder::QuirksMode;
    use scraper::Node;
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
