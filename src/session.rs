use serde::{Deserialize, Serialize};

pub const MAX_COOKIES: usize = 64;
const MAX_COOKIE_VALUE: usize = 8192;
const MAX_COOKIE_TOTAL: usize = 64 * 1024;

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct Cookie {
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub value: String,
    #[serde(default)]
    pub domain: String,
    #[serde(default = "default_path")]
    pub path: String,
    #[serde(default)]
    pub secure: bool,
    #[serde(default)]
    pub http_only: bool,
    #[serde(default)]
    pub expires_at: Option<i64>,
}

fn default_path() -> String {
    "/".into()
}

pub fn normalize_domain(domain: &str) -> Option<String> {
    let domain = domain.trim().trim_start_matches('.').to_ascii_lowercase();
    if domain.is_empty() || domain.len() > 253 {
        return None;
    }
    if !domain
        .split('.')
        .all(|label| !label.is_empty() && label.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-'))
    {
        return None;
    }
    Some(domain)
}

pub fn domain_matches(cookie_domain: &str, allowed_domain: &str) -> bool {
    cookie_domain == allowed_domain || cookie_domain.ends_with(&format!(".{allowed_domain}"))
}

fn valid_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 128
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.'))
}

fn valid_value(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= MAX_COOKIE_VALUE
        && value
            .bytes()
            .all(|b| b >= 0x21 && b < 0x7f && b != b';')
}

/// Filters a cookie blob coming from the shell down to cookies declared by the
/// script's `meta.cookies` (matching name and domain). Other cookies are
/// ignored so a WKWebView store can be passed as-is; declared cookies still have
/// to be valid.
pub fn validate(
    cookies: Vec<Cookie>,
    declared: &[(String, String)],
    now: i64,
) -> Result<Vec<Cookie>, &'static str> {
    let mut total = 0usize;
    let mut out: Vec<Cookie> = vec![];
    for mut cookie in cookies {
        let Some(domain) = normalize_domain(&cookie.domain) else {
            continue;
        };
        if !declared
            .iter()
            .any(|(name, allowed)| name == &cookie.name && domain_matches(&domain, allowed))
        {
            continue;
        }
        if !valid_name(&cookie.name) || !valid_value(&cookie.value) {
            return Err("invalid_cookie");
        }
        total += cookie.value.len();
        if total > MAX_COOKIE_TOTAL {
            return Err("cookies_too_large");
        }
        cookie.domain = domain;
        if cookie.path.is_empty() || !cookie.path.starts_with('/') || cookie.path.len() > 256 {
            cookie.path = "/".into();
        }
        if cookie.expires_at.is_some_and(|exp| exp <= now) {
            continue;
        }
        out.retain(|prior| {
            !(prior.name == cookie.name && prior.domain == cookie.domain && prior.path == cookie.path)
        });
        if out.len() >= MAX_COOKIES {
            return Err("too_many_cookies");
        }
        out.push(cookie);
    }
    Ok(out)
}

pub fn lookup<'a>(
    cookies: &'a [Cookie],
    name: &str,
    now: i64,
) -> Option<&'a Cookie> {
    cookies
        .iter()
        .find(|c| c.name == name && c.expires_at.is_none_or(|exp| exp > now))
}

/// Applies a response `Set-Cookie` header for a declared cookie. Returns true if
/// the jar changed.
pub fn apply_set_cookie(
    jar: &mut Vec<Cookie>,
    header: &str,
    request_host: &str,
    declared: &[(String, String)],
    now: i64,
) -> bool {
    let mut parts = header.split(';');
    let Some(pair) = parts.next() else {
        return false;
    };
    let Some((name, value)) = pair.split_once('=') else {
        return false;
    };
    let name = name.trim();
    let value = value.trim();
    if !valid_name(name) {
        return false;
    }
    let Some(declared_domain) = declared
        .iter()
        .find(|(declared_name, _)| declared_name == name)
        .map(|(_, domain)| domain)
    else {
        return false;
    };
    let mut domain = request_host.to_ascii_lowercase();
    let mut path = "/".to_string();
    let mut secure = false;
    let mut http_only = false;
    let mut expires_at = None;
    let mut max_age = None;
    for attr in parts {
        let Some((key, val)) = attr.split_once('=') else {
            match attr.trim().to_ascii_lowercase().as_str() {
                "secure" => secure = true,
                "httponly" => http_only = true,
                _ => {}
            }
            continue;
        };
        let key = key.trim().to_ascii_lowercase();
        let val = val.trim();
        match key.as_str() {
            "domain" => {
                if let Some(normalized) = normalize_domain(val) {
                    domain = normalized;
                }
            }
            "path" => {
                if val.starts_with('/') && val.len() <= 256 {
                    path = val.to_string();
                }
            }
            "secure" => secure = true,
            "httponly" => http_only = true,
            "max-age" => {
                if let Ok(seconds) = val.parse::<i64>() {
                    max_age = Some(now.saturating_add(seconds.saturating_mul(1000)));
                }
            }
            "expires" => {
                expires_at = chrono::DateTime::parse_from_rfc2822(val)
                    .ok()
                    .map(|date| date.timestamp_millis())
            }
            _ => {}
        }
    }
    expires_at = max_age.or(expires_at);
    let remove = expires_at.is_some_and(|at| at <= now);
    if !domain_matches(&domain, declared_domain) || (!remove && !valid_value(value)) {
        return false;
    }
    let before = jar.len();
    jar.retain(|c| !(c.name == name && c.domain == domain && c.path == path));
    if remove {
        return jar.len() != before;
    }
    if jar.len() >= MAX_COOKIES {
        return false;
    }
    jar.push(Cookie {
        name: name.into(),
        value: value.into(),
        domain,
        path,
        secure,
        http_only,
        expires_at,
    });
    true
}
