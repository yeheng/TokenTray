use super::{BUILTINS, encode_text, valid_secret};
use std::ffi::{CStr, c_char};
use tokentray_credentials::Store;

fn account_name(account: &str) -> bool {
    let Some((kind, source)) = account.split_once(':') else {
        return false;
    };
    matches!(kind, "secret" | "session") && BUILTINS.iter().any(|(id, _)| *id == source)
}

/// # Safety
/// Borrow a NUL-terminated account name. Free the result with tm_string_free.
/// Empty means missing, null means the authenticated store could not be read.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tm_credential_read(account: *const c_char) -> *mut c_char {
    if account.is_null() {
        return std::ptr::null_mut();
    }
    let account = unsafe { CStr::from_ptr(account) }.to_str().unwrap_or("");
    if !account_name(account) {
        return std::ptr::null_mut();
    }
    match Store::local().and_then(|store| store.read(account)) {
        Ok(value) => encode_text(value.unwrap_or_default()),
        Err(_) => std::ptr::null_mut(),
    }
}

/// # Safety
/// Borrow NUL-terminated UTF-8 strings. A null value removes the entry.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tm_credential_write(account: *const c_char, value: *const c_char) -> bool {
    if account.is_null() {
        return false;
    }
    let account = unsafe { CStr::from_ptr(account) }.to_str().unwrap_or("");
    if !account_name(account) {
        return false;
    }
    let Ok(store) = Store::local() else {
        return false;
    };
    if value.is_null() {
        return store.delete(account).is_ok();
    }
    let Ok(value) = unsafe { CStr::from_ptr(value) }.to_str() else {
        return false;
    };
    if account.starts_with("secret:") && !valid_secret(value) {
        return false;
    }
    store.write(account, value).is_ok()
}
