use crate::{
    model::{Health, Observation},
    script::{self, Meta, OperationDecl, RequestSpec, ResponseSpec},
    session::{self, Cookie},
};
use reqwest::{Client, redirect};
use std::{
    collections::{BTreeMap, BTreeSet},
    future::Future,
    pin::Pin,
    time::Duration,
};
use url::Url;

pub struct Authorized {
    pub method: String,
    pub url: String,
    pub headers: Vec<(String, String)>,
    pub host: String,
}

pub struct RawResponse {
    pub status: u16,
    pub headers: BTreeMap<String, String>,
    pub set_cookies: Vec<String>,
    pub body: String,
}

pub trait Transport: Send + Sync {
    fn send<'a>(
        &'a self,
        request: &'a Authorized,
    ) -> Pin<Box<dyn Future<Output = Result<RawResponse, Health>> + Send + 'a>>;
}

fn forbidden_header(name: &str) -> bool {
    matches!(
        name,
        "host"
            | "content-length"
            | "connection"
            | "transfer-encoding"
            | "proxy-authorization"
            | "upgrade"
    )
}

fn render(
    raw: &str,
    op: &OperationDecl,
    secret: Option<&str>,
    jar: &[Cookie],
    now: i64,
) -> Result<String, Health> {
    let mut out = String::new();
    let mut rest = raw;
    while let Some(start) = rest.find("{{") {
        out.push_str(&rest[..start]);
        let after = &rest[start + 2..];
        let Some(end) = after.find("}}") else {
            return Err(Health::ScriptError);
        };
        let key = &after[..end];
        if key.contains('{') || key.contains('}') {
            return Err(Health::ScriptError);
        }
        if let Some(id) = key.strip_prefix("secrets.") {
            if op.secret.as_deref() != Some(id) {
                return Err(Health::ScriptError);
            }
            let Some(secret) = secret.filter(|value| {
                !value.is_empty()
                    && value.len() <= 4096
                    && value.bytes().all(|b| b.is_ascii_graphic())
            }) else {
                return Err(Health::AuthRequired);
            };
            out.push_str(secret);
        } else if let Some(name) = key.strip_prefix("cookies.") {
            if !op.cookies.iter().any(|cookie| cookie == name) {
                return Err(Health::ScriptError);
            }
            let cookie = session::lookup(jar, name, now).ok_or(Health::SessionExpired)?;
            out.push_str(&cookie.value);
        } else {
            return Err(Health::ScriptError);
        }
        rest = &after[end + 2..];
    }
    out.push_str(rest);
    if out
        .bytes()
        .any(|b| b == b'\r' || b == b'\n' || b == 0 || (b < 0x20 && b != b'\t'))
    {
        return Err(Health::ScriptError);
    }
    Ok(out)
}

pub fn authorize(
    request: &RequestSpec,
    meta: &Meta,
    secret: Option<&str>,
    jar: &[Cookie],
    now: i64,
) -> Result<Authorized, Health> {
    if request.url.contains("{{") || request.url.contains("}}") {
        return Err(Health::ScriptError);
    }
    let url = Url::parse(&request.url).map_err(|_| Health::ScriptError)?;
    if url.scheme() != "https"
        || !url.username().is_empty()
        || url.password().is_some()
        || url.fragment().is_some()
    {
        return Err(Health::ScriptError);
    }
    let host = url
        .host_str()
        .ok_or(Health::ScriptError)?
        .to_ascii_lowercase();
    let origin = url.origin().ascii_serialization();
    let method = request.method.to_ascii_uppercase();
    let op = meta
        .operations
        .iter()
        .find(|op| op.origin == origin && op.method == method && op.path == url.path())
        .ok_or(Health::ScriptError)?;
    if let Some(query) = url.query() {
        let mut seen = BTreeSet::new();
        for (key, _) in url.query_pairs() {
            if !op.query.iter().any(|allowed| allowed == key.as_ref())
                || !seen.insert(key.into_owned())
            {
                return Err(Health::ScriptError);
            }
        }
        if query.is_empty() {
            return Err(Health::ScriptError);
        }
    }
    let mut headers = vec![];
    let mut names = BTreeSet::new();
    for (name, value) in &request.headers {
        let lower = name.to_ascii_lowercase();
        if lower.is_empty()
            || !lower
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
            || forbidden_header(&lower)
            || (value.contains("{{secrets.") && lower != "authorization")
            || (value.contains("{{cookies.") && lower != "cookie")
            || !names.insert(lower)
        {
            return Err(Health::ScriptError);
        }
        let rendered = render(value, op, secret, jar, now)?;
        headers.push((name.clone(), rendered));
    }
    Ok(Authorized {
        method,
        url: url.to_string(),
        headers,
        host,
    })
}

fn status_health(status: u16, meta: &Meta) -> Option<Health> {
    match status {
        200..=299 => None,
        401 | 403 => Some(if meta.login.is_some() || !meta.cookies.is_empty() {
            Health::SessionExpired
        } else {
            Health::AuthRequired
        }),
        429 => Some(Health::RateLimited),
        _ => Some(Health::NetworkError),
    }
}

pub struct ReqwestTransport;

impl Transport for ReqwestTransport {
    fn send<'a>(
        &'a self,
        request: &'a Authorized,
    ) -> Pin<Box<dyn Future<Output = Result<RawResponse, Health>> + Send + 'a>> {
        Box::pin(async move {
            let client = Client::builder()
                .https_only(true)
                .redirect(redirect::Policy::none())
                .timeout(Duration::from_secs(12))
                .build()
                .map_err(|_| Health::NetworkError)?;
            let method = reqwest::Method::from_bytes(request.method.as_bytes())
                .map_err(|_| Health::NetworkError)?;
            let mut builder = client.request(method, &request.url);
            for (name, value) in &request.headers {
                builder = builder.header(name, value);
            }
            let mut res = builder.send().await.map_err(|_| Health::NetworkError)?;
            let status = res.status().as_u16();
            let mut headers = BTreeMap::new();
            let mut set_cookies = vec![];
            for (name, value) in res.headers() {
                let name = name.as_str().to_ascii_lowercase();
                let Ok(value) = value.to_str() else {
                    continue;
                };
                if name == "set-cookie" {
                    set_cookies.push(value.to_string());
                } else {
                    headers.entry(name).or_insert_with(|| value.to_string());
                }
            }
            let mut body = Vec::new();
            while let Some(chunk) = res.chunk().await.map_err(|_| Health::NetworkError)? {
                if body.len() + chunk.len() > 2 * 1024 * 1024 {
                    return Err(Health::SchemaChanged);
                }
                body.extend_from_slice(&chunk);
            }
            Ok(RawResponse {
                status,
                headers,
                set_cookies,
                body: String::from_utf8_lossy(&body).into_owned(),
            })
        })
    }
}

async fn blocking<T: Send + 'static>(
    work: impl FnOnce() -> Result<T, script::ScriptError> + Send + 'static,
) -> Result<T, Health> {
    tokio::task::spawn_blocking(work)
        .await
        .map_err(|_| Health::ScriptError)?
        .map_err(|_| Health::ScriptError)
}

pub struct FetchOutcome {
    pub result: Result<Observation, Health>,
    pub cookies: Vec<Cookie>,
    pub retry_at: Option<i64>,
}

fn retry_at(value: &str, now: i64) -> Option<i64> {
    let value = value.trim();
    let at = match value.parse::<u32>() {
        Ok(seconds) => now + i64::from(seconds) * 1000,
        Err(_) => chrono::DateTime::parse_from_rfc2822(value)
            .ok()?
            .timestamp_millis(),
    };
    (at > now).then_some(at)
}

pub async fn fetch<T: Transport>(
    source: &str,
    meta: &Meta,
    clock: fn() -> i64,
    secret: Option<&str>,
    cookies: Vec<Cookie>,
    transport: &T,
) -> FetchOutcome {
    let mut now = clock();
    let mut jar = cookies;
    let fail = |jar: Vec<Cookie>, health: Health| FetchOutcome {
        result: Err(health),
        cookies: jar,
        retry_at: None,
    };
    let source_owned = source.to_string();
    let mut request = match blocking(move || script::request(&source_owned, now)).await {
        Ok(request) => request,
        Err(health) => return fail(jar, health),
    };
    let mut responses: Vec<ResponseSpec> = vec![];
    loop {
        let authorized = match authorize(&request, meta, secret, &jar, now) {
            Ok(authorized) => authorized,
            Err(health) => return fail(jar, health),
        };
        let raw = match transport.send(&authorized).await {
            Ok(raw) => raw,
            Err(health) => return fail(jar, health),
        };
        now = clock();
        let declared = meta.cookie_declarations();
        for header in &raw.set_cookies {
            session::apply_set_cookie(&mut jar, header, &authorized.host, &declared, now);
        }
        if let Some(health) = status_health(raw.status, meta) {
            let mut outcome = fail(jar, health);
            if raw.status == 429 {
                outcome.retry_at = raw
                    .headers
                    .get("retry-after")
                    .and_then(|v| retry_at(v, now));
            }
            return outcome;
        }
        let headers = raw
            .headers
            .into_iter()
            .filter(|(name, _)| {
                meta.response_headers
                    .iter()
                    .any(|allowed| allowed.eq_ignore_ascii_case(name))
            })
            .collect();
        responses.push(ResponseSpec {
            status: raw.status,
            headers,
            body: raw.body,
        });
        let source_next = source.to_string();
        let snapshot = responses.clone();
        let next = match blocking(move || script::next_request(&source_next, &snapshot, now)).await {
            Ok(next) => next,
            Err(health) => return fail(jar, health),
        };
        match next {
            None => break,
            Some(follow_up) => {
                if responses.len() >= script::MAX_STEPS {
                    return fail(jar, Health::ScriptError);
                }
                request = follow_up;
            }
        }
    }
    let source_parse = source.to_string();
    let responses_parse = responses;
    let parsed = blocking(move || script::parse(&source_parse, &responses_parse, now)).await;
    let result = match parsed {
        Ok(value) => script::validate_output(value, now).map_err(|_| Health::SchemaChanged),
        Err(health) => Err(health),
    };
    FetchOutcome {
        result,
        cookies: jar,
        retry_at: None,
    }
}
