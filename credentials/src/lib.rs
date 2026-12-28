//! Local, automatically unlocked storage for TokenTray API keys and cookie jars.
//! Access to both the user key and the encrypted file grants access to the tokens.
use ring::{
    aead::{AES_256_GCM, Aad, LessSafeKey, NONCE_LEN, Nonce, UnboundKey},
    rand::{SecureRandom, SystemRandom},
};
use std::{
    collections::BTreeMap,
    fs::{self, File, OpenOptions},
    io::{self, Read, Write},
    path::{Path, PathBuf},
};
use tempfile::NamedTempFile;
use zeroize::Zeroizing;

#[cfg(unix)]
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt};

const FORMAT: &[u8] = b"TokenTray\x01";
const MAX_BYTES: u64 = 2 * 1024 * 1024;
const KEY_FILE: &str = "device.key";
const DATA_FILE: &str = "tokens.enc";
type Tokens = BTreeMap<String, String>;

pub struct Store {
    keys: PathBuf,
    data: PathBuf,
}

impl Store {
    pub fn local() -> io::Result<Self> {
        Ok(Self {
            keys: dirs::home_dir()
                .filter(|path| path.is_absolute())
                .ok_or(io::ErrorKind::NotFound)?
                .join(".tokentray"),
            data: dirs::data_local_dir()
                .filter(|path| path.is_absolute())
                .ok_or(io::ErrorKind::NotFound)?
                .join("TokenTray/Credentials"),
        })
    }

    pub fn read(&self, account: &str) -> io::Result<Option<String>> {
        if !self.data.try_exists()? {
            return Ok(None);
        }
        let _guard = self.lock()?;
        Ok(self.load()?.remove(account))
    }

    pub fn write(&self, account: &str, value: &str) -> io::Result<()> {
        if account.is_empty() || value.is_empty() || value.contains('\0') {
            return Err(io::ErrorKind::InvalidInput.into());
        }
        self.change(account, Some(value))
    }

    pub fn delete(&self, account: &str) -> io::Result<()> {
        if !self.data.try_exists()? {
            return Ok(());
        }
        self.change(account, None)
    }

    fn lock(&self) -> io::Result<File> {
        private_dir(&self.data)?;
        let path = self.data.join("tokens.lock");
        let mut options = OpenOptions::new();
        options.read(true).write(true).create(true).truncate(false);
        #[cfg(unix)]
        options.mode(0o600).custom_flags(libc::O_NOFOLLOW);
        let lock = options.open(path)?;
        check(&lock.metadata()?, false)?;
        lock.lock()?;
        Ok(lock)
    }

    fn key(&self, create: bool) -> io::Result<LessSafeKey> {
        private_dir(&self.keys)?;
        let path = self.keys.join(KEY_FILE);
        let mut key = Zeroizing::new([0u8; 32]);
        match private_file(&path) {
            Ok(mut file) => {
                if file.metadata()?.len() != 32 {
                    return Err(io::ErrorKind::InvalidData.into());
                }
                file.read_exact(&mut *key)?;
            }
            Err(e) if create && e.kind() == io::ErrorKind::NotFound => {
                random(&mut *key)?;
                let mut file = NamedTempFile::new_in(&self.keys)?;
                file.write_all(&*key)?;
                file.as_file().sync_all()?;
                file.persist_noclobber(path)?;
            }
            Err(e) => return Err(e),
        }
        UnboundKey::new(&AES_256_GCM, &*key)
            .map(LessSafeKey::new)
            .map_err(invalid)
    }

    fn load(&self) -> io::Result<Tokens> {
        let file = match private_file(&self.data.join(DATA_FILE)) {
            Ok(file) => file,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Tokens::new()),
            Err(e) => return Err(e),
        };
        let mut bytes = Zeroizing::new(Vec::new());
        file.take(MAX_BYTES + 1).read_to_end(&mut bytes)?;
        if bytes.len() as u64 > MAX_BYTES
            || bytes.len() < FORMAT.len() + NONCE_LEN + AES_256_GCM.tag_len()
            || !bytes.starts_with(FORMAT)
        {
            return Err(io::ErrorKind::InvalidData.into());
        }
        let (nonce, body) = bytes[FORMAT.len()..].split_at_mut(NONCE_LEN);
        let plain = self
            .key(false)?
            .open_in_place(
                Nonce::try_assume_unique_for_key(nonce).map_err(invalid)?,
                Aad::from(FORMAT),
                body,
            )
            .map_err(invalid)?;
        serde_json::from_slice(plain).map_err(invalid)
    }

    fn change(&self, account: &str, value: Option<&str>) -> io::Result<()> {
        let _guard = self.lock()?;
        // Authenticate the old file first. Never replace unreadable data or regenerate a lost key.
        let mut tokens = self.load()?;
        if let Some(value) = value {
            tokens.insert(account.to_owned(), value.to_owned());
        } else if tokens.remove(account).is_none() {
            return Ok(());
        }
        let path = self.data.join(DATA_FILE);
        if tokens.is_empty() {
            return fs::remove_file(path);
        }
        let mut bytes = Zeroizing::new(serde_json::to_vec(&tokens).map_err(invalid)?);
        if bytes.len() + FORMAT.len() + NONCE_LEN + AES_256_GCM.tag_len() > MAX_BYTES as usize {
            return Err(io::ErrorKind::InvalidInput.into());
        }
        let mut nonce = [0u8; NONCE_LEN];
        random(&mut nonce)?;
        self.key(!path.try_exists()?)?
            .seal_in_place_append_tag(
                Nonce::assume_unique_for_key(nonce),
                Aad::from(FORMAT),
                &mut *bytes,
            )
            .map_err(invalid)?;
        let mut file = NamedTempFile::new_in(&self.data)?;
        file.write_all(FORMAT)?;
        file.write_all(&nonce)?;
        file.write_all(&bytes)?;
        file.as_file().sync_all()?;
        file.persist(path)?;
        Ok(())
    }
}

fn invalid<T>(_: T) -> io::Error {
    io::ErrorKind::InvalidData.into()
}

fn random(bytes: &mut [u8]) -> io::Result<()> {
    SystemRandom::new()
        .fill(bytes)
        .map_err(|_| io::Error::other("randomness unavailable"))
}

fn check(meta: &fs::Metadata, directory: bool) -> io::Result<()> {
    if (directory && !meta.is_dir()) || (!directory && !meta.is_file()) {
        return Err(io::ErrorKind::InvalidData.into());
    }
    #[cfg(unix)]
    if meta.mode() & 0o077 != 0
        || meta.uid() != unsafe { libc::geteuid() }
        || (!directory && meta.nlink() != 1)
    {
        return Err(io::ErrorKind::PermissionDenied.into());
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        if meta.file_attributes() & 0x400 != 0 {
            return Err(io::ErrorKind::PermissionDenied.into());
        }
    }
    Ok(())
}

fn private_dir(path: &Path) -> io::Result<()> {
    let mut builder = fs::DirBuilder::new();
    #[cfg(unix)]
    builder.mode(0o700);
    builder.recursive(true).create(path)?;
    check(&path.symlink_metadata()?, true)
}

fn private_file(path: &Path) -> io::Result<File> {
    check(&path.symlink_metadata()?, false)?;
    let mut options = OpenOptions::new();
    #[cfg(unix)]
    options.custom_flags(libc::O_NOFOLLOW);
    let file = options.read(true).open(path)?;
    check(&file.metadata()?, false)?;
    Ok(file)
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::{TempDir, tempdir};

    fn local(root: &TempDir) -> Store {
        Store {
            keys: root.path().join("keys"),
            data: root.path().join("credentials"),
        }
    }

    #[test]
    fn encrypted_restart_replace_and_remove() {
        let root = tempdir().unwrap();
        let store = local(&root);
        let account = "secret:credits";
        let token = "test-only-billing-credential";
        let cookies = r#"[{"value":"cookie-for-testing","domain":"example.org"}]"#;
        let data = store.data.join(DATA_FILE);
        assert_eq!(store.read(account).unwrap(), None);
        assert!(!store.keys.exists() && !store.data.exists());
        store.write(account, token).unwrap();
        let first = fs::read(&data).unwrap();
        store.write(account, token).unwrap();
        assert_ne!(first, fs::read(&data).unwrap());
        store.write("session:cursor", cookies).unwrap();
        let disk = fs::read(&data).unwrap();
        for value in [account, token, "cookie-for-testing"] {
            assert!(!disk.windows(value.len()).any(|w| w == value.as_bytes()));
        }
        assert_eq!(fs::read(store.keys.join(KEY_FILE)).unwrap().len(), 32);
        let restarted = local(&root);
        assert_eq!(restarted.read(account).unwrap().as_deref(), Some(token));
        restarted.write(account, "new-secret").unwrap();
        assert_eq!(store.read(account).unwrap().as_deref(), Some("new-secret"));
        store.delete(account).unwrap();
        assert_eq!(restarted.read(account).unwrap(), None);
        assert_eq!(
            restarted.read("session:cursor").unwrap().as_deref(),
            Some(cookies)
        );
        store.delete("session:cursor").unwrap();
        assert!(!data.exists());
        store.delete(account).unwrap();
    }

    #[test]
    fn damaged_credentials_never_get_overwritten() {
        let root = tempdir().unwrap();
        let store = local(&root);
        store.write("secret:a", "private").unwrap();
        let data = store.data.join(DATA_FILE);
        let key = store.keys.join(KEY_FILE);
        let original = fs::read(&data).unwrap();
        let reject = || {
            let before = fs::read(&data).unwrap();
            assert!(store.read("secret:a").is_err());
            assert!(store.write("secret:b", "other").is_err());
            assert!(store.delete("secret:a").is_err());
            assert_eq!(fs::read(&data).unwrap(), before);
        };
        for i in [
            0,
            FORMAT.len(),
            FORMAT.len() + NONCE_LEN,
            original.len() - 1,
        ] {
            let mut damaged = original.clone();
            damaged[i] ^= 1;
            fs::write(&data, damaged).unwrap();
            reject();
        }
        fs::write(&data, &original[..10]).unwrap();
        reject();
        fs::write(&data, original).unwrap();
        fs::write(&key, [4; 32]).unwrap();
        reject();
        fs::remove_file(&key).unwrap();
        reject();
        assert!(!key.exists());
    }

    #[cfg(unix)]
    #[test]
    fn rejects_insecure_permissions_and_links() {
        use std::os::unix::fs::{PermissionsExt, symlink};
        let root = tempdir().unwrap();
        let store = local(&root);
        store.write("secret:a", "private").unwrap();
        let key = store.keys.join(KEY_FILE);
        assert_eq!(key.metadata().unwrap().mode() & 0o777, 0o600);
        assert_eq!(store.data.metadata().unwrap().mode() & 0o777, 0o700);
        fs::set_permissions(&key, fs::Permissions::from_mode(0o644)).unwrap();
        assert!(store.read("secret:a").is_err());
        fs::set_permissions(&key, fs::Permissions::from_mode(0o600)).unwrap();
        let copy = root.path().join("other");
        fs::rename(&key, &copy).unwrap();
        symlink(&copy, key).unwrap();
        assert!(store.write("secret:a", "new").is_err());
    }

    #[test]
    fn concurrent_updates_preserve_both_entries() {
        let root = tempdir().unwrap();
        let store = local(&root);
        std::thread::scope(|s| {
            for account in ["secret:a", "secret:b", "session:a"] {
                let store = &store;
                s.spawn(move || store.write(account, account).unwrap());
            }
        });
        for account in ["secret:a", "secret:b", "session:a"] {
            assert_eq!(store.read(account).unwrap().as_deref(), Some(account));
        }
    }
}
