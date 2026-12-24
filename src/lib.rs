mod codex;
mod model;
mod openrouter;
mod policy;
mod script;
mod session;
mod usage;

use model::{Account, Health, MINUTE, Source, VERSION};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    ffi::{CStr, CString, c_char},
    sync::{Arc, Mutex},
    time::{SystemTime, UNIX_EPOCH},
};
use tokio::runtime::{Builder, Runtime};

const BUILTINS: &[(&str, &str)] = &[
    ("deepseek", include_str!("../scripts/deepseek.js")),
    ("siliconflow", include_str!("../scripts/siliconflow.js")),
    ("moonshot", include_str!("../scripts/moonshot.js")),
    (
        "minimax-coding-plan",
        include_str!("../scripts/minimax-coding-plan.js"),
    ),
    (
        "glm-coding-plan",
        include_str!("../scripts/glm-coding-plan.js"),
    ),
    ("kimi-coding", include_str!("../scripts/kimi-coding.js")),
    ("cursor", include_str!("../scripts/cursor.js")),
];

fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as i64
}

fn valid_secret(key: &str) -> bool {
    !key.is_empty() && key.len() <= 4096 && key.bytes().all(|b| b.is_ascii_graphic())
}

#[derive(Clone)]
struct BuiltinScript {
    source: &'static str,
    meta: script::Meta,
}

struct State {
    usage: Result<usage::History, Health>,
    accounts: Vec<Account>,
    scripts: HashMap<String, BuiltinScript>,
    sessions: HashMap<String, Vec<session::Cookie>>,
}

impl State {
    fn source_mut(&mut self, id: &str) -> Option<&mut Source> {
        self.accounts
            .iter_mut()
            .flat_map(|account| account.sources.iter_mut())
            .find(|source| source.id == id)
    }

    fn build() -> Self {
        let mut accounts = model::defaults();
        let mut scripts = HashMap::new();
        for (fallback_id, js) in BUILTINS {
            match script::load_meta(js) {
                Ok(meta) => {
                    let host = meta
                        .operations
                        .first()
                        .and_then(|op| url::Url::parse(&op.origin).ok())
                        .and_then(|url| url.host_str().map(str::to_string));
                    let stale_after = meta
                        .stale_after_ms
                        .unwrap_or(2 * meta.cadence_ms.unwrap_or(300_000));
                    let kind = match meta.kind.as_str() {
                        "official" => "官方接口",
                        "internal" => "非官方接口",
                        _ => "手动",
                    };
                    let id = meta.id.clone();
                    let source = Source {
                        id: id.clone(),
                        kind: meta.kind.clone(),
                        host,
                        scope: meta.scope().to_string(),
                        label: format!("{} · {kind}", meta.name),
                        adapter_version: meta.version,
                        stale_after,
                        secret_label: meta.secret().map(|secret| secret.label.clone()),
                        login_url: meta.login.as_ref().map(|login| login.url.clone()),
                        login_domains: meta
                            .login
                            .as_ref()
                            .map(|login| login.domains.clone())
                            .unwrap_or_default(),
                        console_url: meta.console_url.clone(),
                        fetching: false,
                        fetched_at: None,
                        result: Err(if meta.secret().is_some() || meta.login.is_some() {
                            Health::AuthRequired
                        } else {
                            Health::NoData
                        }),
                    };
                    accounts.push(Account {
                        id: id.clone(),
                        sources: vec![source],
                    });
                    scripts.insert(id, BuiltinScript { source: js, meta });
                }
                Err(_) => {
                    let id = (*fallback_id).to_string();
                    accounts.push(Account {
                        id: id.clone(),
                        sources: vec![Source {
                            id: id.clone(),
                            kind: "internal".into(),
                            host: None,
                            scope: "unknown".into(),
                            label: format!("{fallback_id} · 脚本错误"),
                            adapter_version: 1,
                            stale_after: 10 * MINUTE,
                            secret_label: None,
                            login_url: None,
                            login_domains: vec![],
                            console_url: None,
                            fetching: false,
                            fetched_at: None,
                            result: Err(Health::ScriptError),
                        }],
                    });
                }
            }
        }
        Self {
            usage: Err(Health::NoData),
            accounts,
            scripts,
            sessions: HashMap::new(),
        }
    }
}

pub struct Engine {
    runtime: Runtime,
    state: Arc<Mutex<State>>,
    notify: Option<extern "C" fn()>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Command {
    schema_version: u32,
    command: String,
    #[serde(default)]
    source: Option<String>,
}

impl Engine {
    fn command(&self, bytes: &[u8], key: Option<&str>) -> Value {
        let Ok(cmd) = serde_json::from_slice::<Command>(bytes) else {
            return json!({"error":"invalid_command"});
        };
        if cmd.schema_version != VERSION {
            return json!({"error":"version_mismatch","expected":VERSION,"received":cmd.schema_version});
        }
        match (cmd.command.as_str(), cmd.source.as_deref()) {
            ("refresh_codex", None) if key.is_none() => self.refresh_codex(),
            ("query_credits", None) if key.is_some_and(valid_secret) => {
                self.query_credits(key.unwrap().to_string())
            }
            ("refresh_source", Some(source_id)) => {
                self.refresh_source(source_id.to_string(), key.map(str::to_owned))
            }
            _ => json!({"error":"invalid_command"}),
        }
    }

    fn refresh_codex(&self) -> Value {
        let state = self.state.clone();
        {
            let mut guard = state.lock().unwrap();
            let Some(source) = guard.source_mut("codex-rollout") else {
                return json!({"error":"invalid_command"});
            };
            if source.fetching {
                return json!({"status":"busy"});
            }
            source.fetching = true;
        }
        let notify = self.notify;
        self.runtime.spawn(async move {
            let (result, usage) = tokio::task::spawn_blocking(|| {
                let Some(home) = std::env::home_dir() else {
                    return (Err(Health::ReadError), Err(Health::ReadError));
                };
                let root = home.join(".codex/sessions");
                let time = now();
                (codex::read(&root, time), usage::History::read(&root, time))
            })
            .await
            .unwrap_or((Err(Health::ReadError), Err(Health::ReadError)));
            {
                let mut guard = state.lock().unwrap();
                guard.usage = usage;
                if let Some(source) = guard.source_mut("codex-rollout") {
                    source.fetching = false;
                    source.fetched_at = Some(now());
                    source.result = result;
                }
            }
            if let Some(callback) = notify {
                callback()
            }
        });
        json!({"status":"started"})
    }

    fn query_credits(&self, key: String) -> Value {
        let state = self.state.clone();
        {
            let mut guard = state.lock().unwrap();
            let Some(source) = guard.source_mut("credits") else {
                return json!({"error":"invalid_command"});
            };
            if source.fetching {
                return json!({"status":"busy"});
            }
            source.fetching = true;
            // A new key may belong to a different account.
            source.result = Err(Health::AuthRequired);
            source.fetched_at = None;
        }
        let notify = self.notify;
        self.runtime.spawn(async move {
            let result = openrouter::query(key).await;
            {
                let mut guard = state.lock().unwrap();
                if let Some(source) = guard.source_mut("credits") {
                    source.fetching = false;
                    source.fetched_at = Some(now());
                    source.result = result;
                }
            }
            if let Some(callback) = notify {
                callback()
            }
        });
        json!({"status":"started"})
    }

    fn refresh_source(&self, source_id: String, key: Option<String>) -> Value {
        let state = self.state.clone();
        let (builtin, cookies, secret) = {
            let mut guard = state.lock().unwrap();
            let Some(builtin) = guard.scripts.get(&source_id).cloned() else {
                return json!({"error":"invalid_command"});
            };
            let needs_secret = builtin.meta.secret().is_some();
            let secret = match (needs_secret, key) {
                (true, Some(key)) if valid_secret(&key) => Some(key),
                (true, Some(_)) => return json!({"error":"invalid_secret"}),
                (true, None) => return json!({"error":"secret_required"}),
                (false, Some(_)) => return json!({"error":"invalid_command"}),
                (false, None) => None,
            };
            let Some(source) = guard.source_mut(&source_id) else {
                return json!({"error":"invalid_command"});
            };
            if source.fetching {
                return json!({"status":"busy"});
            }
            source.fetching = true;
            if needs_secret {
                // A new key may belong to a different account.
                source.result = Err(Health::AuthRequired);
                source.fetched_at = None;
            }
            let cookies = guard.sessions.get(&source_id).cloned().unwrap_or_default();
            (builtin, cookies, secret)
        };
        let notify = self.notify;
        let fallback_source = source_id.clone();
        self.runtime.spawn(async move {
            let started = now();
            let initial = cookies.clone();
            let outcome = policy::fetch(
                builtin.source,
                &builtin.meta,
                started,
                secret.as_deref(),
                cookies,
                &policy::ReqwestTransport,
            )
            .await;
            {
                let mut guard = state.lock().unwrap();
                if let Some(source) = guard.source_mut(&fallback_source) {
                    source.fetching = false;
                    source.fetched_at = Some(now());
                    source.result = outcome.result;
                }
                if outcome.cookies != initial {
                    guard.sessions.insert(fallback_source, outcome.cookies);
                }
            }
            if let Some(callback) = notify {
                callback()
            }
        });
        json!({"status":"started"})
    }

    fn session_set(&self, source_id: &str, text: &str) -> Value {
        let Ok(cookies) = serde_json::from_str::<Vec<session::Cookie>>(text) else {
            return json!({"error":"invalid_cookies"});
        };
        let mut guard = self.state.lock().unwrap();
        let Some(builtin) = guard.scripts.get(source_id) else {
            return json!({"error":"invalid_source"});
        };
        let declared = builtin.meta.cookie_declarations();
        if declared.is_empty() {
            return json!({"error":"no_session_auth"});
        }
        let valid = match session::validate(cookies, &declared, now()) {
            Ok(valid) => valid,
            Err(error) => return json!({"error":error}),
        };
        let count = valid.len();
        guard.sessions.insert(source_id.to_string(), valid);
        json!({"status":"ok","count":count})
    }

    fn session_json(&self, source_id: &str) -> String {
        let guard = self.state.lock().unwrap();
        let empty = vec![];
        serde_json::to_string(guard.sessions.get(source_id).unwrap_or(&empty))
            .unwrap_or_else(|_| "[]".into())
    }
}

fn encode(value: Value) -> *mut c_char {
    CString::new(value.to_string()).unwrap().into_raw()
}

fn encode_text(text: String) -> *mut c_char {
    CString::new(text).unwrap_or_default().into_raw()
}

#[unsafe(no_mangle)]
pub extern "C" fn tm_engine_new() -> *mut Engine {
    let Ok(runtime) = Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
    else {
        return std::ptr::null_mut();
    };
    Box::into_raw(Box::new(Engine {
        runtime,
        state: Arc::new(Mutex::new(State::build())),
        notify: None,
    }))
}

/// # Safety
/// Pass a live engine and a callback valid until destruction. Subscribe before starting work.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tm_subscribe(engine: &mut Engine, callback: extern "C" fn()) {
    engine.notify = Some(callback);
}

/// # Safety
/// Pass a live engine. Free the result once with tm_string_free.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tm_snapshot_json(engine: &Engine) -> *mut c_char {
    let guard = engine.state.lock().unwrap();
    let time = now();
    let mut snapshot = model::snapshot(&guard.accounts, time);
    snapshot["dashboard"]["token_usage"] = usage::view(&guard.usage, time);
    encode(snapshot)
}

/// # Safety
/// Pass a live engine, a NUL-terminated command and a nullable NUL-terminated key.
/// Free the result once with tm_string_free.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tm_command_json(
    engine: &Engine,
    command: *const c_char,
    key: *const c_char,
) -> *mut c_char {
    if command.is_null() {
        return encode(json!({"error":"invalid_command"}));
    }
    let key = if key.is_null() {
        None
    } else {
        Some(unsafe { CStr::from_ptr(key) }.to_str().unwrap_or(""))
    };
    encode(engine.command(unsafe { CStr::from_ptr(command) }.to_bytes(), key))
}

/// # Safety
/// Pass a live engine, NUL-terminated source id and cookie JSON array.
/// Free the result once with tm_string_free.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tm_session_set(
    engine: &Engine,
    source: *const c_char,
    cookies: *const c_char,
) -> *mut c_char {
    if source.is_null() || cookies.is_null() {
        return encode(json!({"error":"invalid_cookies"}));
    }
    let source = unsafe { CStr::from_ptr(source) }.to_str().unwrap_or("");
    let cookies = unsafe { CStr::from_ptr(cookies) }.to_str().unwrap_or("");
    encode(engine.session_set(source, cookies))
}

/// # Safety
/// Pass a live engine and NUL-terminated source id. Free the result once with tm_string_free.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tm_session_json(engine: &Engine, source: *const c_char) -> *mut c_char {
    if source.is_null() {
        return encode_text("[]".into());
    }
    let source = unsafe { CStr::from_ptr(source) }.to_str().unwrap_or("");
    encode_text(engine.session_json(source))
}

/// # Safety
/// Pass an unreleased string returned by this library.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tm_string_free(s: *mut c_char) {
    if !s.is_null() {
        drop(unsafe { CString::from_raw(s) })
    }
}

/// # Safety
/// Pass the unique live engine once. Do not call from its callback.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tm_engine_free(engine: *mut Engine) {
    if !engine.is_null() {
        drop(unsafe { Box::from_raw(engine) })
    }
}

#[cfg(test)]
mod tests;
