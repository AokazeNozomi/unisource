use ego_tree::NodeId;
use scraper::Html;
use std::collections::HashMap;
use std::sync::atomic::{AtomicI64, Ordering};
use std::sync::{LazyLock, Mutex, MutexGuard};

/// Global atomic counter for unique handle generation.
static NEXT_HANDLE: AtomicI64 = AtomicI64::new(1);

fn next_handle() -> i64 {
    NEXT_HANDLE.fetch_add(1, Ordering::Relaxed)
}

/// Wrapper confining `scraper::Html` strictly inside the process-global mutex.
///
/// SAFETY: `SendHtml` is private to this module and is only ever accessed while
/// holding `STORE`'s mutex guard. Neither `Html` nor any `StrTendril` escapes
/// the guard, so non-atomic tendril reference counts are never touched
/// concurrently across threads.
struct SendHtml(Html);

unsafe impl Send for SendHtml {}

/// A parsed document with its base URI.
pub struct DocEntry {
    html: SendHtml,
    pub base_uri: String,
}

impl DocEntry {
    pub fn html(&self) -> &Html {
        &self.html.0
    }

    pub fn html_mut(&mut self) -> &mut Html {
        &mut self.html.0
    }
}

/// A node reference: NodeId + owning document handle.
#[derive(Clone, Copy)]
pub struct NodeEntry {
    pub node_id: NodeId,
    pub doc_handle: i64,
    pub is_text: bool,
}

#[derive(Default)]
struct HandleStore {
    documents: HashMap<i64, DocEntry>,
    nodes: HashMap<i64, NodeEntry>,
    node_lists: HashMap<i64, Vec<NodeEntry>>,
}

static STORE: LazyLock<Mutex<HandleStore>> = LazyLock::new(|| Mutex::new(HandleStore::default()));

fn lock_store() -> MutexGuard<'static, HandleStore> {
    STORE.lock().unwrap_or_else(|e| e.into_inner())
}

pub fn store_document(html: Html, base_uri: String) -> i64 {
    let handle = next_handle();
    lock_store().documents.insert(
        handle,
        DocEntry {
            html: SendHtml(html),
            base_uri,
        },
    );
    handle
}

pub fn store_node(entry: NodeEntry) -> i64 {
    let handle = next_handle();
    lock_store().nodes.insert(handle, entry);
    handle
}

pub fn store_nodes(entries: Vec<NodeEntry>) -> Vec<i64> {
    if entries.is_empty() {
        return Vec::new();
    }
    let mut store = lock_store();
    entries
        .into_iter()
        .map(|entry| {
            let handle = next_handle();
            store.nodes.insert(handle, entry);
            handle
        })
        .collect()
}

pub fn store_node_list(entries: Vec<NodeEntry>) -> i64 {
    let handle = next_handle();
    lock_store().node_lists.insert(handle, entries);
    handle
}

/// Access a document or node atomically under a single lock.
pub fn with_doc_or_node<R>(
    handle: i64,
    on_doc: impl FnOnce(&DocEntry) -> R,
    on_node: impl FnOnce(&NodeEntry, &DocEntry) -> R,
) -> Option<R> {
    let store = lock_store();
    if let Some(doc) = store.documents.get(&handle) {
        return Some(on_doc(doc));
    }
    let entry = *store.nodes.get(&handle)?;
    let doc = store.documents.get(&entry.doc_handle)?;
    Some(on_node(&entry, doc))
}

/// Access a document mutably, whether `handle` refers directly to a document or
/// to a node owned by that document.
pub fn with_owning_doc_mut<R>(handle: i64, f: impl FnOnce(&mut DocEntry) -> R) -> Option<R> {
    let mut store = lock_store();
    let doc_handle = if store.documents.contains_key(&handle) {
        handle
    } else {
        store.nodes.get(&handle)?.doc_handle
    };
    store.documents.get_mut(&doc_handle).map(f)
}

/// Get a node entry by handle.
pub fn get_node(handle: i64) -> Option<NodeEntry> {
    lock_store().nodes.get(&handle).copied()
}

/// Access a node's document and the node entry together.
pub fn with_node_doc<R>(handle: i64, f: impl FnOnce(&NodeEntry, &DocEntry) -> R) -> Option<R> {
    let store = lock_store();
    let entry = *store.nodes.get(&handle)?;
    let doc = store.documents.get(&entry.doc_handle)?;
    Some(f(&entry, doc))
}

/// Access a node's document mutably and the node entry together.
pub fn with_node_doc_mut<R>(
    handle: i64,
    f: impl FnOnce(&NodeEntry, &mut DocEntry) -> R,
) -> Option<R> {
    let mut store = lock_store();
    let entry = *store.nodes.get(&handle)?;
    let doc = store.documents.get_mut(&entry.doc_handle)?;
    Some(f(&entry, doc))
}

/// Get the node list entries by handle.
pub fn get_node_list(handle: i64) -> Option<Vec<NodeEntry>> {
    lock_store().node_lists.get(&handle).cloned()
}

/// Free a handle from any store. When freeing a document handle, also remove
/// any node entries referencing that document.
pub fn free_handle(handle: i64) {
    let mut store = lock_store();
    if store.documents.remove(&handle).is_some() {
        store.nodes.retain(|_, entry| entry.doc_handle != handle);
    }
    store.nodes.remove(&handle);
    store.node_lists.remove(&handle);
}

/// Release all handles in the global store.
pub fn release_all() {
    let mut store = lock_store();
    store.documents.clear();
    store.nodes.clear();
    store.node_lists.clear();
}

/// Check if a handle is a document.
pub fn is_document(handle: i64) -> bool {
    lock_store().documents.contains_key(&handle)
}
