//! The index key: 32 random bytes per account and device, kept in the OS
//! keyring (Windows Credential Manager, the macOS login keychain, the Secret
//! Service on Linux and the BSDs) and nowhere else.
//!
//! With no keyring there is no index. Element's desktop falls back to the
//! constant passphrase `"DEFAULT_PASSPHRASE"` in that case, which leaves the
//! decrypted messages on disk as good as unencrypted; we refuse instead and say
//! why (`KeyringUnavailable`).

use std::sync::Arc;

use keyring_core::{api::CredentialStore, Entry, Error as KeyringError};

use super::store::{IndexError, IndexErrorCode, Result};

const SERVICE: &str = "app.prinny.event-index";
const KEY_BYTES: usize = 32;

fn platform_store() -> Result<Arc<CredentialStore>> {
    #[cfg(target_os = "windows")]
    let store = windows_native_keyring_store::Store::new();
    #[cfg(target_os = "macos")]
    let store = apple_native_keyring_store::keychain::Store::new();
    #[cfg(all(unix, not(target_os = "macos")))]
    let store = zbus_secret_service_keyring_store::Store::new();

    match store {
        Ok(store) => {
            let store: Arc<CredentialStore> = store;
            Ok(store)
        }
        Err(e) => Err(unavailable(e)),
    }
}

fn unavailable(e: KeyringError) -> IndexError {
    IndexError::new(
        IndexErrorCode::KeyringUnavailable,
        format!("no system keyring to keep the search index key in: {e}"),
    )
}

fn entry(user_id: &str, device_id: &str) -> Result<Entry> {
    let store = platform_store()?;
    Entry::new_in_store(&store, SERVICE, &format!("{user_id}|{device_id}")).map_err(unavailable)
}

fn decode(hex: &str) -> Option<[u8; KEY_BYTES]> {
    if hex.len() != KEY_BYTES * 2 {
        return None;
    }
    let mut key = [0u8; KEY_BYTES];
    for (i, byte) in key.iter_mut().enumerate() {
        *byte = u8::from_str_radix(hex.get(i * 2..i * 2 + 2)?, 16).ok()?;
    }
    Some(key)
}

/// The stored key, or `None` when there is none (or it is not one of ours).
pub fn load(user_id: &str, device_id: &str) -> Result<Option<[u8; KEY_BYTES]>> {
    match entry(user_id, device_id)?.get_password() {
        Ok(hex) => Ok(decode(&hex)),
        Err(KeyringError::NoEntry) => Ok(None),
        Err(e) => Err(unavailable(e)),
    }
}

/// Makes and stores a new key, replacing any old one.
pub fn create(user_id: &str, device_id: &str) -> Result<[u8; KEY_BYTES]> {
    let mut key = [0u8; KEY_BYTES];
    getrandom::fill(&mut key)
        .map_err(|e| IndexError::new(IndexErrorCode::Io, format!("no randomness: {e}")))?;

    let hex: String = key.iter().map(|b| format!("{b:02x}")).collect();
    entry(user_id, device_id)?
        .set_password(&hex)
        .map_err(unavailable)?;

    // Read back: a keyring that accepts a write and then loses it (a locked
    // collection, a store that keeps nothing) would leave an index no later
    // session can open.
    match load(user_id, device_id)? {
        Some(stored) if stored == key => Ok(key),
        _ => Err(IndexError::new(
            IndexErrorCode::KeyringUnavailable,
            "the system keyring did not keep the search index key",
        )),
    }
}

pub fn delete(user_id: &str, device_id: &str) -> Result<()> {
    match entry(user_id, device_id)?.delete_credential() {
        Ok(()) | Err(KeyringError::NoEntry) => Ok(()),
        Err(e) => Err(unavailable(e)),
    }
}

#[cfg(test)]
mod tests {
    use super::decode;

    #[test]
    fn decodes_only_our_hex() {
        let hex = "00ff".repeat(16);
        let key = decode(&hex).unwrap();
        assert_eq!(key[0], 0);
        assert_eq!(key[1], 255);
        assert!(decode("00ff").is_none());
        assert!(decode(&"zz".repeat(32)).is_none());
        assert!(decode(&"é".repeat(32)).is_none());
    }
}
