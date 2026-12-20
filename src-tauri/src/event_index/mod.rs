//! Persistent search index for end-to-end encrypted rooms, desktop only.
//!
//! The homeserver cannot search encrypted rooms (it holds only ciphertext), so
//! the page crawls their history, decrypts it and hands the events here. They
//! are kept in an encrypted SQLCipher database with an FTS5 index (`store.rs`)
//! whose key lives in the OS keyring (`key.rs`), one index per account and
//! device under `<app data>/EventStore/<hash>/`.
//!
//! This is our counterpart of Element desktop's Seshat. Seshat itself cannot be
//! linked into this app: it pins `serde = "=1.0.118"` and `serde_json =
//! "=1.0.61"` for tantivy 0.12, and Tauri needs newer releases of both, which
//! cargo cannot put in one build.
//!
//! The page drives everything (`utils/eventIndex/` in cinny): what to crawl,
//! when, and what counts as an indexable event. This side stores, searches and
//! never reaches the network. Every command runs on a blocking thread: SQLite
//! and the keyring calls (D-Bus on Linux) block.

#[cfg(not(mobile))]
mod key;
#[cfg(not(mobile))]
mod query;
#[cfg(not(mobile))]
mod store;

#[cfg(not(mobile))]
use std::fs;
#[cfg(not(mobile))]
use std::path::PathBuf;
#[cfg(not(mobile))]
use std::sync::{Arc, Mutex};

#[cfg(not(mobile))]
use sha2::{Digest, Sha256};
#[cfg(not(mobile))]
use tauri::{AppHandle, Manager, Runtime, State};

#[cfg(not(mobile))]
use store::{
    AddResult, Checkpoint, IndexError, IndexErrorCode, IndexEvent, OpenInfo, Result, SearchArgs,
    SearchPage, Stats, Store, Tokenizer,
};

#[cfg(not(mobile))]
const STORE_DIR: &str = "EventStore";

#[cfg(not(mobile))]
struct Open {
    store: Store,
    user_id: String,
    device_id: String,
}

#[cfg(not(mobile))]
#[derive(Default)]
pub struct EventIndexState(Arc<Mutex<Option<Open>>>);

#[cfg(not(mobile))]
fn root<R: Runtime>(app: &AppHandle<R>) -> Result<PathBuf> {
    let dir = app
        .path()
        .app_data_dir()
        .map_err(|e| IndexError::new(IndexErrorCode::Io, e.to_string()))?;
    Ok(dir.join(STORE_DIR))
}

/// One directory per account and device, named by a hash so the account
/// name is not written in plain text on disk.
#[cfg(not(mobile))]
fn index_dir(root: &std::path::Path, user_id: &str, device_id: &str) -> PathBuf {
    let digest = Sha256::digest(format!("{user_id}|{device_id}").as_bytes());
    root.join(hex::encode(&digest[..16]))
}

#[cfg(not(mobile))]
fn not_open() -> IndexError {
    IndexError::new(IndexErrorCode::NotOpen, "the search index is not open")
}

/// Runs `f` on a blocking thread with the open index.
#[cfg(not(mobile))]
async fn with_store<T, F>(state: &EventIndexState, f: F) -> Result<T>
where
    T: Send + 'static,
    F: FnOnce(&mut Store) -> Result<T> + Send + 'static,
{
    let inner = state.0.clone();
    tauri::async_runtime::spawn_blocking(move || {
        let mut guard = inner
            .lock()
            .map_err(|_| IndexError::new(IndexErrorCode::Io, "index state poisoned"))?;
        let open = guard.as_mut().ok_or_else(not_open)?;
        f(&mut open.store)
    })
    .await
    .map_err(|e| IndexError::new(IndexErrorCode::Io, e.to_string()))?
}

#[cfg(not(mobile))]
fn validate_ids(user_id: &str, device_id: &str) -> Result<()> {
    if !user_id.starts_with('@') || !user_id.contains(':') || device_id.is_empty() {
        return Err(IndexError::new(
            IndexErrorCode::Invalid,
            "need a Matrix user id and a device id",
        ));
    }
    Ok(())
}

/// Opens the index of this account and device, creating it (and its key)
/// when there is none. An index that cannot be read any more (key gone
/// from the keyring, a key that does not decrypt it, an older schema) is
/// deleted and started over: it holds only what can be crawled again.
#[cfg(not(mobile))]
fn open_blocking(
    root: PathBuf,
    user_id: String,
    device_id: String,
    tokenizer: Tokenizer,
) -> Result<(Open, OpenInfo)> {
    let dir = index_dir(&root, &user_id, &device_id);

    let mut started_over = false;
    let key = match key::load(&user_id, &device_id)? {
        Some(key) => key,
        None => {
            if dir.exists() {
                fs::remove_dir_all(&dir)?;
                started_over = true;
            }
            key::create(&user_id, &device_id)?
        }
    };

    let (store, mut info) = match Store::open(&dir, &key, tokenizer) {
        Ok(opened) => opened,
        Err(e) if matches!(e.code, IndexErrorCode::WrongKey | IndexErrorCode::Invalid) => {
            eprintln!("[event-index] starting over: {e}");
            fs::remove_dir_all(&dir)?;
            started_over = true;
            Store::open(&dir, &key, tokenizer)?
        }
        Err(e) => return Err(e),
    };
    info.created |= started_over;

    Ok((
        Open {
            store,
            user_id,
            device_id,
        },
        info,
    ))
}

#[cfg(not(mobile))]
#[tauri::command]
pub async fn event_index_open<R: Runtime>(
    app: AppHandle<R>,
    state: State<'_, EventIndexState>,
    user_id: String,
    device_id: String,
    tokenizer: Tokenizer,
) -> Result<OpenInfo> {
    validate_ids(&user_id, &device_id)?;
    let root = root(&app)?;
    let inner = state.0.clone();

    tauri::async_runtime::spawn_blocking(move || {
        let mut guard = inner
            .lock()
            .map_err(|_| IndexError::new(IndexErrorCode::Io, "index state poisoned"))?;

        if let Some(open) = guard.as_mut() {
            if open.user_id == user_id && open.device_id == device_id {
                let retokenized = open.store.tokenizer() != tokenizer;
                if retokenized {
                    open.store.retokenize(tokenizer)?;
                }
                return Ok(OpenInfo {
                    created: false,
                    retokenized,
                    event_count: open.store.stats()?.event_count,
                });
            }
        }

        // Another account's index, if any, is closed first.
        *guard = None;
        let (open, info) = open_blocking(root, user_id, device_id, tokenizer)?;
        *guard = Some(open);
        Ok(info)
    })
    .await
    .map_err(|e| IndexError::new(IndexErrorCode::Io, e.to_string()))?
}

#[cfg(not(mobile))]
#[tauri::command]
pub async fn event_index_close(state: State<'_, EventIndexState>) -> Result<()> {
    let inner = state.0.clone();
    tauri::async_runtime::spawn_blocking(move || {
        if let Ok(mut guard) = inner.lock() {
            *guard = None;
        }
    })
    .await
    .map_err(|e| IndexError::new(IndexErrorCode::Io, e.to_string()))
}

/// Deletes the index of this account and device, and its key. Used when
/// the user turns search indexing off and on logout.
#[cfg(not(mobile))]
#[tauri::command]
pub async fn event_index_delete<R: Runtime>(
    app: AppHandle<R>,
    state: State<'_, EventIndexState>,
    user_id: String,
    device_id: String,
) -> Result<()> {
    validate_ids(&user_id, &device_id)?;
    let root = root(&app)?;
    let inner = state.0.clone();

    tauri::async_runtime::spawn_blocking(move || {
        let mut guard = inner
            .lock()
            .map_err(|_| IndexError::new(IndexErrorCode::Io, "index state poisoned"))?;
        if guard
            .as_ref()
            .is_some_and(|open| open.user_id == user_id && open.device_id == device_id)
        {
            *guard = None;
        }

        let dir = index_dir(&root, &user_id, &device_id);
        if !dir.exists() {
            // Never made (or already gone): the keyring is left alone, so a
            // logout of an account that never used the index cannot raise a
            // keyring unlock prompt.
            return Ok(());
        }
        fs::remove_dir_all(&dir)?;

        // The data is gone either way; a key left behind decrypts nothing.
        if let Err(e) = key::delete(&user_id, &device_id) {
            eprintln!("[event-index] could not delete the key: {e}");
        }
        Ok(())
    })
    .await
    .map_err(|e| IndexError::new(IndexErrorCode::Io, e.to_string()))?
}

/// Deletes every index on this machine. For "clear login data", where the
/// account is no longer known. Keys left in the keyring decrypt nothing.
#[cfg(not(mobile))]
#[tauri::command]
pub async fn event_index_delete_all<R: Runtime>(
    app: AppHandle<R>,
    state: State<'_, EventIndexState>,
) -> Result<()> {
    let root = root(&app)?;
    let inner = state.0.clone();

    tauri::async_runtime::spawn_blocking(move || {
        if let Ok(mut guard) = inner.lock() {
            *guard = None;
        }
        if root.exists() {
            fs::remove_dir_all(&root)?;
        }
        Ok(())
    })
    .await
    .map_err(|e| IndexError::new(IndexErrorCode::Io, e.to_string()))?
}

#[cfg(not(mobile))]
#[tauri::command]
pub async fn event_index_add(
    state: State<'_, EventIndexState>,
    events: Vec<IndexEvent>,
    checkpoint: Option<Checkpoint>,
    old_checkpoint: Option<Checkpoint>,
) -> Result<AddResult> {
    with_store(&state, move |store| {
        store.add_events(&events, checkpoint.as_ref(), old_checkpoint.as_ref())
    })
    .await
}

#[cfg(not(mobile))]
#[tauri::command]
pub async fn event_index_delete_events(
    state: State<'_, EventIndexState>,
    event_ids: Vec<String>,
) -> Result<usize> {
    with_store(&state, move |store| store.delete_events(&event_ids)).await
}

#[cfg(not(mobile))]
#[tauri::command]
pub async fn event_index_delete_room(
    state: State<'_, EventIndexState>,
    room_id: String,
) -> Result<usize> {
    with_store(&state, move |store| store.delete_room(&room_id)).await
}

#[cfg(not(mobile))]
#[tauri::command]
pub async fn event_index_search(
    state: State<'_, EventIndexState>,
    args: SearchArgs,
) -> Result<SearchPage> {
    with_store(&state, move |store| store.search(&args)).await
}

#[cfg(not(mobile))]
#[tauri::command]
pub async fn event_index_checkpoints(state: State<'_, EventIndexState>) -> Result<Vec<Checkpoint>> {
    with_store(&state, |store| store.checkpoints()).await
}

#[cfg(not(mobile))]
#[tauri::command]
pub async fn event_index_add_checkpoint(
    state: State<'_, EventIndexState>,
    checkpoint: Checkpoint,
) -> Result<()> {
    with_store(&state, move |store| store.add_checkpoint(&checkpoint)).await
}

#[cfg(not(mobile))]
#[tauri::command]
pub async fn event_index_remove_checkpoint(
    state: State<'_, EventIndexState>,
    checkpoint: Checkpoint,
) -> Result<()> {
    with_store(&state, move |store| store.remove_checkpoint(&checkpoint)).await
}

#[cfg(not(mobile))]
#[tauri::command]
pub async fn event_index_indexed_rooms(state: State<'_, EventIndexState>) -> Result<Vec<String>> {
    with_store(&state, |store| store.indexed_rooms()).await
}

#[cfg(not(mobile))]
#[tauri::command]
pub async fn event_index_stats(state: State<'_, EventIndexState>) -> Result<Stats> {
    with_store(&state, |store| store.stats()).await
}

#[cfg(not(mobile))]
#[cfg(test)]
mod tests {
    use super::index_dir;
    use std::path::Path;

    #[test]
    fn index_dir_hides_the_account_and_separates_devices() {
        let root = Path::new("/r");
        let a = index_dir(root, "@alice:example.org", "DEV1");
        let b = index_dir(root, "@alice:example.org", "DEV2");
        assert_ne!(a, b);
        let name = a.file_name().unwrap().to_str().unwrap();
        assert_eq!(name.len(), 32);
        assert!(!name.contains("alice"));
    }
}

// `generate_handler!` lists the same commands on every target. The page never
// calls these on a phone (it checks the platform first); they exist so the
// handler list compiles, and refuse.
#[cfg(mobile)]
const DESKTOP_ONLY: &str = "the search index is desktop only";

#[cfg(mobile)]
#[derive(Default)]
pub struct EventIndexState;

#[cfg(mobile)]
#[tauri::command]
pub fn event_index_open() -> Result<(), String> {
    Err(DESKTOP_ONLY.to_owned())
}

#[cfg(mobile)]
#[tauri::command]
pub fn event_index_close() -> Result<(), String> {
    Err(DESKTOP_ONLY.to_owned())
}

#[cfg(mobile)]
#[tauri::command]
pub fn event_index_delete() -> Result<(), String> {
    Err(DESKTOP_ONLY.to_owned())
}

#[cfg(mobile)]
#[tauri::command]
pub fn event_index_delete_all() -> Result<(), String> {
    Err(DESKTOP_ONLY.to_owned())
}

#[cfg(mobile)]
#[tauri::command]
pub fn event_index_add() -> Result<(), String> {
    Err(DESKTOP_ONLY.to_owned())
}

#[cfg(mobile)]
#[tauri::command]
pub fn event_index_delete_events() -> Result<(), String> {
    Err(DESKTOP_ONLY.to_owned())
}

#[cfg(mobile)]
#[tauri::command]
pub fn event_index_delete_room() -> Result<(), String> {
    Err(DESKTOP_ONLY.to_owned())
}

#[cfg(mobile)]
#[tauri::command]
pub fn event_index_search() -> Result<(), String> {
    Err(DESKTOP_ONLY.to_owned())
}

#[cfg(mobile)]
#[tauri::command]
pub fn event_index_checkpoints() -> Result<(), String> {
    Err(DESKTOP_ONLY.to_owned())
}

#[cfg(mobile)]
#[tauri::command]
pub fn event_index_add_checkpoint() -> Result<(), String> {
    Err(DESKTOP_ONLY.to_owned())
}

#[cfg(mobile)]
#[tauri::command]
pub fn event_index_remove_checkpoint() -> Result<(), String> {
    Err(DESKTOP_ONLY.to_owned())
}

#[cfg(mobile)]
#[tauri::command]
pub fn event_index_indexed_rooms() -> Result<(), String> {
    Err(DESKTOP_ONLY.to_owned())
}

#[cfg(mobile)]
#[tauri::command]
pub fn event_index_stats() -> Result<(), String> {
    Err(DESKTOP_ONLY.to_owned())
}
