use crate::handle_store::with_node_doc_mut;
use crate::{cstr_to_str, ffi_guard};
use ego_tree::NodeId;
use html5ever::Attribute;
use markup5ever::{ns, LocalName, QualName};
use scraper::{Html, Node};
use std::ffi::c_char;
use tendril::StrTendril;

fn make_qname(local: &str) -> QualName {
    QualName::new(None, ns!(), LocalName::from(local))
}

/// Rebuild a scraper Element from its name and a new set of attributes.
/// This creates a fresh Element with new OnceCell caches, invalidating any
/// stale cached `id` or `classes` from the old Element.
fn rebuild_element(
    node_mut: &mut ego_tree::NodeMut<Node>,
    new_attrs: Vec<(QualName, StrTendril)>,
) {
    if let Node::Element(ref el) = node_mut.value() {
        let new_el = scraper::node::Element::new(
            el.name.clone(),
            new_attrs
                .iter()
                .map(|(k, v)| Attribute {
                    name: k.clone(),
                    value: v.clone(),
                })
                .collect(),
        );
        *node_mut.value() = Node::Element(new_el);
    }
}

/// Set or insert an attribute value, rebuilding the Element to invalidate caches.
fn upsert_attr(node_mut: &mut ego_tree::NodeMut<Node>, key: &str, value: &str) {
    if let Node::Element(ref el) = node_mut.value() {
        let mut new_attrs: Vec<_> = el.attrs.clone();
        let qname = make_qname(key);
        match new_attrs.binary_search_by(|attr| attr.0.cmp(&qname)) {
            Ok(idx) => {
                new_attrs[idx].1 = value.into();
            }
            Err(idx) => {
                new_attrs.insert(idx, (qname, value.into()));
            }
        }
        rebuild_element(node_mut, new_attrs);
    }
}

/// Remove an attribute by local name, rebuilding the Element to invalidate caches.
fn remove_attr(node_mut: &mut ego_tree::NodeMut<Node>, key: &str) {
    if let Node::Element(ref el) = node_mut.value() {
        let qname = make_qname(key);
        let mut new_attrs: Vec<_> = el.attrs.clone();
        if let Ok(idx) = new_attrs.binary_search_by(|attr| attr.0.cmp(&qname)) {
            new_attrs.remove(idx);
        }
        rebuild_element(node_mut, new_attrs);
    }
}

// ---------------------------------------------------------------------------
// Attribute mutations
// ---------------------------------------------------------------------------

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_set_attr(
    handle: i64,
    key: *const c_char,
    value: *const c_char,
) {
    ffi_guard((), || {
        let key_str = match unsafe { cstr_to_str(key) } {
            Some(s) => s,
            None => return,
        };
        let val_str = match unsafe { cstr_to_str(value) } {
            Some(s) => s,
            None => return,
        };
        with_node_doc_mut(handle, |entry, doc| {
            if let Some(mut node_mut) = doc.html_mut().tree.get_mut(entry.node_id) {
                upsert_attr(&mut node_mut, key_str, val_str);
            }
        });
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_remove_attr(
    handle: i64,
    key: *const c_char,
) {
    ffi_guard((), || {
        let key_str = match unsafe { cstr_to_str(key) } {
            Some(s) => s,
            None => return,
        };
        with_node_doc_mut(handle, |entry, doc| {
            if let Some(mut node_mut) = doc.html_mut().tree.get_mut(entry.node_id) {
                remove_attr(&mut node_mut, key_str);
            }
        });
    });
}

// ---------------------------------------------------------------------------
// Class mutations
// ---------------------------------------------------------------------------

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_add_class(
    handle: i64,
    name: *const c_char,
) {
    ffi_guard((), || {
        let name_str = match unsafe { cstr_to_str(name) } {
            Some(s) => s,
            None => return,
        };
        with_node_doc_mut(handle, |entry, doc| {
            if let Some(mut node_mut) = doc.html_mut().tree.get_mut(entry.node_id) {
                let current = if let Node::Element(ref el) = node_mut.value() {
                    el.attr("class").unwrap_or("").to_string()
                } else {
                    return;
                };
                if !current.split_whitespace().any(|c| c == name_str) {
                    let new_class = if current.is_empty() {
                        name_str.to_string()
                    } else {
                        format!("{current} {name_str}")
                    };
                    upsert_attr(&mut node_mut, "class", &new_class);
                }
            }
        });
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_remove_class(
    handle: i64,
    name: *const c_char,
) {
    ffi_guard((), || {
        let name_str = match unsafe { cstr_to_str(name) } {
            Some(s) => s,
            None => return,
        };
        with_node_doc_mut(handle, |entry, doc| {
            if let Some(mut node_mut) = doc.html_mut().tree.get_mut(entry.node_id) {
                let current = if let Node::Element(ref el) = node_mut.value() {
                    el.attr("class").unwrap_or("").to_string()
                } else {
                    return;
                };
                let new_classes: Vec<&str> = current
                    .split_whitespace()
                    .filter(|c| *c != name_str)
                    .collect();
                if new_classes.is_empty() {
                    remove_attr(&mut node_mut, "class");
                } else {
                    upsert_attr(&mut node_mut, "class", &new_classes.join(" "));
                }
            }
        });
    });
}

// ---------------------------------------------------------------------------
// DOM mutations
// ---------------------------------------------------------------------------

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_set_text(
    handle: i64,
    text: *const c_char,
) {
    ffi_guard((), || {
        let text_str = match unsafe { cstr_to_str(text) } {
            Some(s) => s,
            None => return,
        };
        with_node_doc_mut(handle, |entry, doc| {
            remove_all_children(doc.html_mut(), entry.node_id);
            let text_node = Node::Text(scraper::node::Text {
                text: text_str.into(),
            });
            if let Some(mut node_mut) = doc.html_mut().tree.get_mut(entry.node_id) {
                node_mut.append(text_node);
            }
        });
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_set_html(
    handle: i64,
    html: *const c_char,
) {
    ffi_guard((), || {
        let html_str = match unsafe { cstr_to_str(html) } {
            Some(s) => s,
            None => return,
        };
        with_node_doc_mut(handle, |entry, doc| {
            remove_all_children(doc.html_mut(), entry.node_id);
            let fragment = Html::parse_fragment(html_str);
            transplant_children(&fragment, doc.html_mut(), entry.node_id);
        });
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_remove_element(handle: i64) {
    ffi_guard((), || {
        with_node_doc_mut(handle, |entry, doc| {
            if let Some(mut node_mut) = doc.html_mut().tree.get_mut(entry.node_id) {
                node_mut.detach();
            }
        });
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_remove_node(handle: i64) {
    ffi_guard((), || {
        with_node_doc_mut(handle, |entry, doc| {
            if let Some(mut node_mut) = doc.html_mut().tree.get_mut(entry.node_id) {
                node_mut.detach();
            }
        });
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_prepend(
    handle: i64,
    html: *const c_char,
) {
    ffi_guard((), || {
        let html_str = match unsafe { cstr_to_str(html) } {
            Some(s) => s,
            None => return,
        };
        with_node_doc_mut(handle, |entry, doc| {
            let fragment = Html::parse_fragment(html_str);
            let first_child = doc
                .html()
                .tree
                .get(entry.node_id)
                .and_then(|n| n.first_child())
                .map(|c| c.id());

            let trees = collect_fragment_trees(&fragment);

            match first_child {
                Some(fc_id) => {
                    for subtree in trees {
                        insert_tree_before(&mut doc.html_mut().tree, fc_id, &subtree);
                    }
                }
                None => {
                    for subtree in trees {
                        append_tree(&mut doc.html_mut().tree, entry.node_id, &subtree);
                    }
                }
            }
        });
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_append(
    handle: i64,
    html: *const c_char,
) {
    ffi_guard((), || {
        let html_str = match unsafe { cstr_to_str(html) } {
            Some(s) => s,
            None => return,
        };
        with_node_doc_mut(handle, |entry, doc| {
            let fragment = Html::parse_fragment(html_str);
            transplant_children(&fragment, doc.html_mut(), entry.node_id);
        });
    });
}

// ---------------------------------------------------------------------------
// TextNode mutations
// ---------------------------------------------------------------------------

#[unsafe(no_mangle)]
pub unsafe extern "C" fn scraper_set_text_node_text(
    handle: i64,
    text: *const c_char,
) {
    ffi_guard((), || {
        let text_str = match unsafe { cstr_to_str(text) } {
            Some(s) => s,
            None => return,
        };
        with_node_doc_mut(handle, |entry, doc| {
            if let Some(mut node_mut) = doc.html_mut().tree.get_mut(entry.node_id) {
                if let Node::Text(ref mut t) = node_mut.value() {
                    t.text = text_str.into();
                }
            }
        });
    });
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

fn remove_all_children(html: &mut Html, node_id: NodeId) {
    let child_ids: Vec<NodeId> = html
        .tree
        .get(node_id)
        .map(|n| n.children().map(|c| c.id()).collect())
        .unwrap_or_default();
    for child_id in child_ids {
        if let Some(mut child_mut) = html.tree.get_mut(child_id) {
            child_mut.detach();
        }
    }
}

/// Check if a node is an implicit html5ever wrapper element (html, head, body).
fn is_implicit_wrapper(node: &Node) -> bool {
    if let Node::Element(el) = node {
        matches!(el.name.local.as_ref(), "html" | "head" | "body")
    } else {
        false
    }
}

/// Maximum DOM nesting depth copied during fragment cloning / mutation.
/// Keeps deep untrusted HTML fragments from overflowing the native call stack
/// during mutation or subsequent serialization.
const MAX_DOM_DEPTH: usize = 512;

fn node_depth(tree: &ego_tree::Tree<Node>, node_id: NodeId) -> usize {
    tree.get(node_id).map(|n| n.ancestors().count()).unwrap_or(0)
}

/// Iteratively append all descendants of `src_root` under `dst_root_id`,
/// stopping once depth reaches `MAX_DOM_DEPTH`.
fn append_children_iterative(
    dst_tree: &mut ego_tree::Tree<Node>,
    dst_root_id: NodeId,
    src_root: ego_tree::NodeRef<Node>,
    initial_depth: usize,
) {
    let mut stack = vec![(dst_root_id, src_root, initial_depth)];
    while let Some((parent_id, src_node, depth)) = stack.pop() {
        if depth >= MAX_DOM_DEPTH {
            continue;
        }
        for child in src_node.children() {
            let new_child_id = match dst_tree.get_mut(parent_id) {
                Some(mut parent_mut) => parent_mut.append(child.value().clone()).id(),
                None => break,
            };
            if child.has_children() {
                stack.push((new_child_id, child, depth + 1));
            }
        }
    }
}

/// Append a cloned tree as a child of `parent_id`.
fn append_tree(dst_tree: &mut ego_tree::Tree<Node>, parent_id: NodeId, src: &ego_tree::Tree<Node>) {
    let parent_depth = node_depth(dst_tree, parent_id);
    if parent_depth >= MAX_DOM_DEPTH {
        return;
    }
    let root = src.root();
    let new_id = match dst_tree.get_mut(parent_id) {
        Some(mut parent_mut) => parent_mut.append(root.value().clone()).id(),
        None => return,
    };
    append_children_iterative(dst_tree, new_id, root, parent_depth + 1);
}

/// Insert a cloned tree immediately before `sibling_id`.
fn insert_tree_before(
    dst_tree: &mut ego_tree::Tree<Node>,
    sibling_id: NodeId,
    src: &ego_tree::Tree<Node>,
) {
    let sibling_depth = node_depth(dst_tree, sibling_id);
    if sibling_depth > MAX_DOM_DEPTH {
        return;
    }
    let root = src.root();
    let new_id = match dst_tree.get_mut(sibling_id) {
        Some(mut sib_mut) => sib_mut.insert_before(root.value().clone()).id(),
        None => return,
    };
    append_children_iterative(dst_tree, new_id, root, sibling_depth);
}

/// Iteratively clone a node and all its descendants from a fragment tree.
fn clone_subtree(node_ref: &ego_tree::NodeRef<Node>) -> ego_tree::Tree<Node> {
    let mut tree = ego_tree::Tree::new(node_ref.value().clone());
    let root_id = tree.root().id();
    append_children_iterative(&mut tree, root_id, *node_ref, 0);
    tree
}

/// Collect content nodes from a parsed fragment, unwrapping implicit html5ever
/// wrapper elements (html, head, body) iteratively and cloning full subtrees.
fn collect_fragment_trees(fragment: &Html) -> Vec<ego_tree::Tree<Node>> {
    let mut trees = Vec::new();
    let mut stack: Vec<(ego_tree::NodeRef<Node>, usize)> = fragment
        .tree
        .root()
        .children()
        .collect::<Vec<_>>()
        .into_iter()
        .rev()
        .map(|child| (child, 0usize))
        .collect();

    while let Some((node_ref, depth)) = stack.pop() {
        if matches!(node_ref.value(), Node::Document) || is_implicit_wrapper(node_ref.value()) {
            if depth >= MAX_DOM_DEPTH {
                continue;
            }
            let children: Vec<_> = node_ref.children().collect();
            for child in children.into_iter().rev() {
                stack.push((child, depth + 1));
            }
        } else {
            trees.push(clone_subtree(&node_ref));
        }
    }
    trees
}

fn transplant_children(fragment: &Html, target_html: &mut Html, target_node_id: NodeId) {
    let trees = collect_fragment_trees(fragment);
    for subtree in trees {
        append_tree(&mut target_html.tree, target_node_id, &subtree);
    }
}
