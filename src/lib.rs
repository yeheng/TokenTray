mod credentials;
#[cfg(feature = "desktop")]
mod desktop;
#[cfg(feature = "desktop")]
mod tray_panel;
mod codex;
mod model;
mod policy;
mod script;
mod session;
mod subscription;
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
use usage::pricing;

const BUILTINS: &[(&str, &str)] = &[
    ("credits", include_str!("../scripts/openrouter.js")),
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
    usage: usage::Histories,
    usage_fetching: bool,
    accounts: Vec<Account>,
    scripts: HashMap<String, BuiltinScript>,
    sessions: HashMap<String, Vec<session::Cookie>>,
    requests: HashMap<String, tokio::task::JoinHandle<()>>,
}

impl State {
    fn reset_source(&mut self, id: &str) {
        if let Some(task) = self.requests.remove(id) {
            task.abort();
        }
        self.sessions.remove(id);
        if let Some(source) = self.source_mut(id) {
            source.fetching = false;
            source.fetched_at = None;
            source.retry_at = None;
            source.result = Err(Health::AuthRequired);
        }
    }

    fn source_mut(&mut self, id: &str) -> Option<&mut Source> {
        self.accounts
            .iter_mut()
            .flat_map(|account| account.sources.iter_mut())
            .find(|source| source.id == id)
    }

    fn build() -> Self {
        let mut accounts = model::defaults();
        let mut scripts = HashMap::new();
        for &(fallback_id, js) in BUILTINS {
            // Keep the v4 account/source pair openrouter/credits.
            let account_id = match fallback_id {
                "credits" => "openrouter",
                id => id,
            };
            match script::load_meta(js) {
                Ok(meta) if meta.id == fallback_id => {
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
                        cadence_ms: Some(meta.cadence_ms.unwrap_or(300_000)),
                        retry_at: None,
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
                        id: account_id.into(),
                        sources: vec![source],
                    });
                    scripts.insert(id, BuiltinScript { source: js, meta });
                }
                _ => {
                    accounts.push(Account {
                        id: account_id.into(),
                        sources: vec![Source {
                            id: fallback_id.into(),
                            kind: "internal".into(),
                            host: None,
                            scope: "unknown".into(),
                            label: format!("{fallback_id} · 脚本错误"),
                            adapter_version: 1,
                            cadence_ms: None,
                            retry_at: None,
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
            usage: usage::Histories::new(),
            usage_fetching: false,
            accounts,
            scripts,
            sessions: HashMap::new(),
            requests: HashMap::new(),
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
            ("refresh_codex", None) if key.is_none() => self.refresh_local(Some(usage::CODEX_ID)),
            ("refresh_local", None) if key.is_none() => self.refresh_local(None),
            ("refresh_local", Some(id)) if key.is_none() => match usage::agent_id(id) {
                Some(source) => self.refresh_local(Some(source)),
                None => json!({"error":"invalid_command"}),
            },
            ("query_credits", None) if key.is_some_and(valid_secret) => {
                self.refresh_source("credits".into(), key.map(str::to_owned))
            }
            ("refresh_source", Some(source_id)) => {
                self.refresh_source(source_id.to_string(), key.map(str::to_owned))
            }
            ("reset_source", Some(id)) if key.is_none() => {
                let mut state = self.state.lock().unwrap();
                if !state.scripts.contains_key(id) {
                    return json!({"error":"invalid_source"});
                }
                state.reset_source(id);
                json!({"status":"ok"})
            }
            _ => json!({"error":"invalid_command"}),
        }
    }

    fn refresh_local(&self, only: Option<&'static str>) -> Value {
        let state = self.state.clone();
        let quota = only.is_none_or(|id| id == usage::CODEX_ID);
        let previous = {
            let mut guard = state.lock().unwrap();
            if guard.usage_fetching {
                return json!({"status":"busy"});
            }
            guard.usage_fetching = true;
            if quota && let Some(source) = guard.source_mut(usage::CODEX_ID) {
                source.fetching = true;
            }
            guard.usage.clone()
        };
        let notify = self.notify;
        self.runtime.spawn(async move {
            let (result, usage) = tokio::task::spawn_blocking(move || {
                let home = std::env::home_dir();
                let time = now();
                let result = match home.as_ref() {
                    Some(home) if quota => codex::read(&home.join(".codex/sessions"), time),
                    _ => Err(Health::ReadError),
                };
                (result, usage::read(home.as_deref(), time, only, &previous))
            })
            .await
            .unwrap_or_else(|_| {
                (
                    Err(Health::ReadError),
                    usage::read(None, now(), only, &usage::Histories::new()),
                )
            });
            {
                let mut guard = state.lock().unwrap();
                guard.usage_fetching = false;
                guard.usage.extend(usage);
                if quota && let Some(source) = guard.source_mut(usage::CODEX_ID) {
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
        let mut guard = self.state.lock().unwrap();
        let (builtin, cookies, secret) = {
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
        let id = source_id.clone();
        let task = self.runtime.spawn(async move {
            let initial = cookies.clone();
            let outcome = policy::fetch(
                builtin.source,
                &builtin.meta,
                now,
                secret.as_deref(),
                cookies,
                &policy::ReqwestTransport,
            )
            .await;
            {
                let mut guard = state.lock().unwrap();
                // A removed source may already have been added again with different credentials.
                if !guard
                    .requests
                    .get(&source_id)
                    .is_some_and(|task| task.id() == tokio::task::id())
                {
                    return;
                }
                guard.requests.remove(&source_id);
                if let Some(source) = guard.source_mut(&source_id) {
                    source.fetching = false;
                    source.fetched_at = Some(now());
                    source.retry_at = outcome.retry_at;
                    source.result = outcome.result;
                }
                if outcome.cookies != initial {
                    guard.sessions.insert(source_id, outcome.cookies);
                }
            }
            if let Some(callback) = notify {
                callback()
            }
        });
        guard.requests.insert(id, task);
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
        let clearing = cookies.is_empty();
        let valid = match session::validate(cookies, &declared, now()) {
            Ok(valid) => valid,
            Err(error) => return json!({"error":error}),
        };
        let count = valid.len();
        // A login window can report unrelated cookies before its session is ready.
        if clearing || count > 0 {
            guard.reset_source(source_id);
            guard.sessions.insert(source_id.to_string(), valid);
        }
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

/// # Safety
/// Pass a NUL-terminated request on a background thread. Free the response with tm_string_free.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tm_subscription_json(request: *const c_char) -> *mut c_char {
    if request.is_null() {
        return encode(json!({"status":"invalid_command"}));
    }
    encode(subscription::handle(
        unsafe { CStr::from_ptr(request) }.to_bytes(),
    ))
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
pub unsafe extern "C" fn tm_overview_json(engine: &Engine) -> *mut c_char {
    let guard = engine.state.lock().unwrap();
    let mut snapshot = model::snapshot(&guard.accounts, now());
    snapshot["dashboard"]["usage_fetching"] = Value::Bool(guard.usage_fetching);
    encode(snapshot)
}

/// # Safety
/// Pass a live engine. Free the result once with tm_string_free.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tm_snapshot_json(engine: &Engine) -> *mut c_char {
    usage_snapshot(engine, &pricing::BUILTINS)
}

/// # Safety
/// Pass a live engine and a NUL-terminated JSON price map. Invalid prices return null.
/// Free the result with tm_string_free.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tm_priced_snapshot_json(
    engine: &Engine,
    prices: *const c_char,
) -> *mut c_char {
    if prices.is_null() {
        return std::ptr::null_mut();
    }
    let Some(prices) = pricing::configured(unsafe { CStr::from_ptr(prices) }.to_bytes()) else {
        return std::ptr::null_mut();
    };
    usage_snapshot(engine, &prices)
}

fn usage_snapshot(engine: &Engine, prices: &pricing::Prices) -> *mut c_char {
    let guard = engine.state.lock().unwrap();
    let time = now();
    let mut snapshot = model::snapshot(&guard.accounts, time);
    let sources = usage::view(&guard.usage, time, prices);
    snapshot["dashboard"]["builtin_prices"] = json!(&*pricing::BUILTINS);
    snapshot["dashboard"]["token_usage"] = usage::legacy(&sources);
    snapshot["dashboard"]["agent_usage"] = Value::Array(sources);
    snapshot["dashboard"]["usage_fetching"] = Value::Bool(guard.usage_fetching);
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
