use crate::model::{MINUTE, Measure, Observation};
use rquickjs::{Context, Module, Runtime, Value};
use rust_decimal::Decimal;
use serde::{Deserialize, Serialize};
use serde_json::{Value as Json, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    time::{Duration, Instant},
};
use url::Url;

pub const WALL_CLOCK: Duration = Duration::from_millis(200);
pub const MAX_STEPS: usize = 5;
const MEMORY_LIMIT: usize = 16 * 1024 * 1024;
const STACK_LIMIT: usize = 512 * 1024;
const MAX_JSON: usize = 2 * 1024 * 1024;
const MAX_BALANCES: usize = 12;
const PRELUDE: &str = include_str!("../scripts/quota-common.js");

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ScriptError;

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct OperationDecl {
    pub origin: String,
    pub method: String,
    pub path: String,
    #[serde(default)]
    pub secret: Option<String>,
    #[serde(default)]
    pub cookies: Vec<String>,
    #[serde(default)]
    pub query: Vec<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SecretDecl {
    pub id: String,
    pub label: String,
    #[serde(default)]
    pub kind: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CookieDecl {
    pub name: String,
    pub domain: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct LoginDecl {
    pub url: String,
    pub domains: Vec<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Meta {
    pub id: String,
    pub name: String,
    pub version: u32,
    pub kind: String,
    #[serde(default)]
    pub scope: Option<String>,
    pub operations: Vec<OperationDecl>,
    #[serde(default)]
    pub secrets: Vec<SecretDecl>,
    #[serde(default)]
    pub cookies: Vec<CookieDecl>,
    #[serde(default)]
    pub login: Option<LoginDecl>,
    #[serde(default)]
    pub response_headers: Vec<String>,
    #[serde(default)]
    pub paths: Vec<Json>,
    #[serde(default)]
    pub cadence_ms: Option<i64>,
    #[serde(default)]
    pub stale_after_ms: Option<i64>,
    #[serde(default)]
    pub console_url: Option<String>,
}

impl Meta {
    pub fn scope(&self) -> &str {
        self.scope.as_deref().unwrap_or("unknown")
    }

    pub fn secret(&self) -> Option<&SecretDecl> {
        self.secrets.first()
    }

    pub fn cookie_declarations(&self) -> Vec<(String, String)> {
        self.cookies
            .iter()
            .map(|c| (c.name.clone(), c.domain.clone()))
            .collect()
    }
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RequestSpec {
    pub method: String,
    pub url: String,
    #[serde(default)]
    pub headers: BTreeMap<String, String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct ResponseSpec {
    pub status: u16,
    pub headers: BTreeMap<String, String>,
    pub body: String,
}

pub fn window_spec(window: &str) -> Option<(i64, i64)> {
    match window {
        "rolling_5h" => Some((300, 300)),
        "weekly" => Some((10080, 10080)),
        "monthly" => Some((43200, 31 * 1440)),
        _ => None,
    }
}

fn token(text: &str, max: usize) -> bool {
    !text.is_empty()
        && text.len() <= max
        && text
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.'))
}

fn https_origin(text: &str) -> Option<String> {
    let url = Url::parse(text).ok()?;
    if url.scheme() != "https"
        || !url.username().is_empty()
        || url.password().is_some()
        || url.fragment().is_some()
        || url.query().is_some()
        || url.path() != "/"
    {
        return None;
    }
    Some(url.origin().ascii_serialization())
}

fn validate_meta(meta: &mut Meta) -> Result<(), ScriptError> {
    if !token(&meta.id, 32)
        || meta.id.len() > 48
        || meta.name.is_empty()
        || meta.name.chars().count() > 48
        || meta.version == 0
    {
        return Err(ScriptError);
    }
    if !matches!(meta.kind.as_str(), "official" | "internal" | "manual") {
        return Err(ScriptError);
    }
    if !matches!(meta.scope().to_owned().as_str(), "unknown" | "personal" | "organization") {
        return Err(ScriptError);
    }
    if !meta.paths.is_empty() {
        return Err(ScriptError);
    }
    if meta.operations.is_empty() || meta.operations.len() > 8 {
        return Err(ScriptError);
    }
    if meta.secrets.len() > 1 {
        return Err(ScriptError);
    }
    for secret in &meta.secrets {
        if !token(&secret.id, 32)
            || secret.label.is_empty()
            || secret.label.chars().count() > 40
            || !matches!(secret.kind.as_str(), "" | "api_key")
        {
            return Err(ScriptError);
        }
    }
    if meta.cookies.len() > 8 {
        return Err(ScriptError);
    }
    for cookie in &mut meta.cookies {
        if !token(&cookie.name, 128) {
            return Err(ScriptError);
        }
        cookie.domain = crate::session::normalize_domain(&cookie.domain).ok_or(ScriptError)?;
    }
    for op in &mut meta.operations {
        op.origin = https_origin(&op.origin).ok_or(ScriptError)?;
        op.method = op.method.to_ascii_uppercase();
        if op.method != "GET"
            || !op.path.starts_with('/')
            || op.path.contains(['?', '#'])
            || op.path.len() > 512
        {
            return Err(ScriptError);
        }
        if let Some(secret) = &op.secret
            && !meta.secrets.iter().any(|declared| &declared.id == secret)
        {
            return Err(ScriptError);
        }
        for cookie in &op.cookies {
            if !meta.cookies.iter().any(|declared| &declared.name == cookie) {
                return Err(ScriptError);
            }
        }
        if !op.query.iter().all(|q| token(q, 64)) {
            return Err(ScriptError);
        }
    }
    if let Some(login) = &mut meta.login {
        let url = Url::parse(&login.url).map_err(|_| ScriptError)?;
        if url.scheme() != "https" || url.host_str().is_none() {
            return Err(ScriptError);
        }
        if login.domains.is_empty() || login.domains.len() > 8 {
            return Err(ScriptError);
        }
        for domain in &mut login.domains {
            *domain = crate::session::normalize_domain(domain).ok_or(ScriptError)?;
        }
        for cookie in &meta.cookies {
            if !login
                .domains
                .iter()
                .any(|domain| crate::session::domain_matches(&cookie.domain, domain))
            {
                return Err(ScriptError);
            }
        }
    }
    if meta.response_headers.len() > 8 {
        return Err(ScriptError);
    }
    for header in &meta.response_headers {
        let header = header.to_ascii_lowercase();
        if !token(&header, 64) || header == "set-cookie" {
            return Err(ScriptError);
        }
    }
    if meta.cadence_ms.is_some_and(|ms| !(10_000..=86_400_000).contains(&ms))
        || meta
            .stale_after_ms
            .is_some_and(|ms| !(10_000..=86_400_000).contains(&ms))
    {
        return Err(ScriptError);
    }
    if let Some(console) = &meta.console_url {
        let url = Url::parse(console).map_err(|_| ScriptError)?;
        if url.scheme() != "https" {
            return Err(ScriptError);
        }
    }
    Ok(())
}

pub(crate) fn run(
    source: &str,
    now: i64,
    name: &str,
    args: Option<&[Json]>,
) -> Result<Option<Json>, ScriptError> {
    if source.len() > MAX_JSON {
        return Err(ScriptError);
    }
    let runtime = Runtime::new().map_err(|_| ScriptError)?;
    runtime.set_memory_limit(MEMORY_LIMIT);
    runtime.set_max_stack_size(STACK_LIMIT);
    let deadline = Instant::now() + WALL_CLOCK;
    runtime.set_interrupt_handler(Some(Box::new(move || Instant::now() >= deadline)));
    let context = Context::full(&runtime).map_err(|_| ScriptError)?;
    let text = context
        .with(|ctx| -> rquickjs::Result<Option<String>> {
            ctx.eval::<(), _>(format!("Date.now = () => {now};"))?;
            let module = Module::declare(ctx.clone(), "script.js", format!("{PRELUDE}\n{source}"))?;
            let (module, promise) = module.eval()?;
            promise.finish::<()>()?;
            let namespace = module.namespace()?;
            let value: Value = namespace.get(name)?;
            let result = match args {
                None => value,
                Some(args) => {
                    if value.is_undefined() {
                        return Ok(None);
                    }
                    let function = value.into_function().ok_or(rquickjs::Error::FromJs {
                        from: "value",
                        to: "function",
                        message: None,
                    })?;
                    let result: Value = match args {
                        [a] => {
                            let a = ctx.json_parse(a.to_string())?;
                            function.call((a,))?
                        }
                        [a, b] => {
                            let a = ctx.json_parse(a.to_string())?;
                            let b = ctx.json_parse(b.to_string())?;
                            function.call((a, b))?
                        }
                        [] => function.call(())?,
                        _ => {
                            return Err(rquickjs::Error::TooManyArgs {
                                expected: 2,
                                given: args.len(),
                            });
                        }
                    };
                    result
                }
            };
            if result.is_undefined() {
                return Ok(None);
            }
            let Some(text) = ctx.json_stringify(result)? else {
                return Ok(None);
            };
            Ok(Some(text.to_string()?))
        })
        .map_err(|_| ScriptError)?;
    let Some(text) = text else {
        return Ok(None);
    };
    if text.len() > MAX_JSON {
        return Err(ScriptError);
    }
    serde_json::from_str(&text).map(Some).map_err(|_| ScriptError)
}

pub fn load_meta(source: &str) -> Result<Meta, ScriptError> {
    let value = run(source, 0, "meta", None)?.ok_or(ScriptError)?;
    let mut meta: Meta = serde_json::from_value(value).map_err(|_| ScriptError)?;
    validate_meta(&mut meta)?;
    Ok(meta)
}

pub fn request(source: &str, now: i64) -> Result<RequestSpec, ScriptError> {
    let ctx = json!({ "now": now });
    let value = run(source, now, "request", Some(&[ctx]))?.ok_or(ScriptError)?;
    serde_json::from_value(value).map_err(|_| ScriptError)
}

pub fn next_request(
    source: &str,
    responses: &[ResponseSpec],
    now: i64,
) -> Result<Option<RequestSpec>, ScriptError> {
    let responses = serde_json::to_value(responses).map_err(|_| ScriptError)?;
    let ctx = json!({ "now": now });
    match run(source, now, "next", Some(&[responses, ctx]))? {
        None | Some(Json::Null) => Ok(None),
        Some(value) => serde_json::from_value(value).map(Some).map_err(|_| ScriptError),
    }
}

pub fn parse(source: &str, responses: &[ResponseSpec], now: i64) -> Result<Json, ScriptError> {
    let responses = serde_json::to_value(responses).map_err(|_| ScriptError)?;
    let ctx = json!({ "now": now });
    run(source, now, "parse", Some(&[responses, ctx]))?.ok_or(ScriptError)
}

fn text_field<'a>(object: &'a serde_json::Map<String, Json>, key: &str) -> Option<&'a str> {
    object.get(key)?.as_str()
}

fn valid_id(text: &str) -> bool {
    token(text, 32)
}

fn valid_percent(value: &Json) -> Option<f64> {
    let pct = value.as_f64()?;
    if pct.is_finite() && pct >= 0. { Some(pct) } else { None }
}

fn valid_observed(value: &Json, now: i64) -> Option<i64> {
    let observed = value.as_i64()?;
    if observed > 0 && observed <= now + 5 * MINUTE && observed >= now - 5 * MINUTE {
        Some(observed)
    } else {
        None
    }
}

fn valid_money(value: &Json, currency: &str) -> Option<Decimal> {
    if currency.len() != 3 || !currency.bytes().all(|b| b.is_ascii_uppercase()) {
        return None;
    }
    let amount = value.as_str()?;
    if amount.is_empty() || amount.len() > 64 || amount.contains(['e', 'E', '+']) {
        return None;
    }
    if !amount
        .strip_prefix('-')
        .unwrap_or(amount)
        .bytes()
        .all(|b| b.is_ascii_digit() || b == b'.')
    {
        return None;
    }
    Decimal::from_str_exact(amount).ok()
}

/// Validates script output. Structural conflicts (unknown window identity,
/// duplicate ids or windows) invalidate the whole source; a single malformed
/// or out-of-range balance is hidden while the rest remain visible.
pub fn validate_output(value: Json, now: i64) -> Result<Observation, ()> {
    let Some(object) = value.as_object() else {
        return Err(());
    };
    let Some(balances) = object.get("balances").and_then(Json::as_array) else {
        return Err(());
    };
    if balances.is_empty() || balances.len() > MAX_BALANCES {
        return Err(());
    }
    let mut ids = BTreeSet::new();
    let mut windows = BTreeSet::new();
    let mut measures = vec![];
    let mut hidden = 0usize;
    for balance in balances {
        let Some(entry) = balance.as_object() else {
            return Err(());
        };
        let Some(id) = text_field(entry, "id").filter(|id| valid_id(id)) else {
            return Err(());
        };
        if !ids.insert(id.to_string()) {
            return Err(());
        }
        let Some(kind) = text_field(entry, "kind") else {
            return Err(());
        };
        let Some(label) = text_field(entry, "label").filter(|l| !l.is_empty() && l.chars().count() <= 40)
        else {
            hidden += 1;
            continue;
        };
        let Some(observed_at) = entry.get("observed_at").and_then(|v| valid_observed(v, now)) else {
            hidden += 1;
            continue;
        };
        let Some(measure) = entry.get("measure").and_then(Json::as_object) else {
            hidden += 1;
            continue;
        };
        match kind {
            "quota" => {
                let Some(window) = text_field(entry, "window") else {
                    return Err(());
                };
                let Some((minutes, cap)) = window_spec(window) else {
                    return Err(());
                };
                if !windows.insert(window.to_string()) {
                    return Err(());
                }
                if measure.get("type").and_then(Json::as_str) != Some("percent") {
                    return Err(());
                }
                let Some(pct) = measure.get("pct").and_then(valid_percent) else {
                    hidden += 1;
                    continue;
                };
                let resets_at = match entry.get("resets_at") {
                    None | Some(Json::Null) => None,
                    Some(value) => match value.as_i64() {
                        Some(reset) if reset > 0 => {
                            let cap_ms = cap * MINUTE;
                            if reset.saturating_sub(observed_at) > cap_ms {
                                hidden += 1;
                                continue;
                            }
                            Some(reset)
                        }
                        _ => {
                            hidden += 1;
                            continue;
                        }
                    },
                };
                measures.push(Measure::Quota {
                    id: id.to_string(),
                    title: label.to_string(),
                    minutes,
                    used: pct,
                    resets_at,
                    observed_at,
                    confidence: match entry.get("derived") {
                        Some(Json::Bool(true)) => "derived",
                        None | Some(Json::Bool(false)) => "reported",
                        _ => return Err(()),
                    },
                });
            }
            "credit" => {
                if entry.get("resets_at").is_some_and(|v| !v.is_null()) {
                    hidden += 1;
                    continue;
                }
                let Some(currency) = measure.get("currency").and_then(Json::as_str) else {
                    hidden += 1;
                    continue;
                };
                if measure.get("type").and_then(Json::as_str) != Some("money") {
                    return Err(());
                }
                let amount = measure.get("amount").unwrap_or(&Json::Null);
                let (amount, confidence) = if amount.is_object() {
                    let total = valid_money(&amount["total"], currency);
                    let spent = valid_money(&amount["spent"], currency)
                        .filter(|v| !v.is_sign_negative());
                    let delta = total.zip(spent).and_then(|(t, s)| t.checked_sub(s));
                    (delta, "derived")
                } else {
                    (valid_money(amount, currency), "reported")
                };
                let Some(amount) = amount else {
                    hidden += 1;
                    continue;
                };
                measures.push(Measure::Credit {
                    id: id.to_string(),
                    title: label.to_string(),
                    amount,
                    currency: currency.to_string(),
                    observed_at,
                    confidence,
                });
            }
            _ => {
                hidden += 1;
            }
        }
    }
    if measures.is_empty() {
        return Err(());
    }
    let _ = hidden;
    Ok(Observation { measures })
}
