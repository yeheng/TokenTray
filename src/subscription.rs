// The CLIs own OAuth. Only validated plan windows cross the FFI boundary.
use crate::{codex::open, model::quota_identity, now};
use chrono::DateTime;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    fs,
    io::{Read, Write},
    os::{
        fd::AsRawFd,
        unix::fs::{DirBuilderExt, PermissionsExt},
    },
    path::{Path, PathBuf},
    process::{Command, Stdio},
    time::{Duration, Instant},
};

#[cfg(test)]
mod tests;

type Result<T> = std::result::Result<T, &'static str>;
const FORMAT: &str = "schema_changed";
const AUTH: &str = "auth_required";
const IO: &str = "read_error";
const NETWORK: &str = "network_error";
const MAX: u64 = 2 * 1024 * 1024;

#[derive(Deserialize, PartialEq)]
#[serde(rename_all = "lowercase")]
enum Provider {
    Codex,
    Claude,
    Grok,
}

#[derive(Deserialize, PartialEq)]
#[serde(rename_all = "lowercase")]
enum Action {
    Login,
    Refresh,
    Logout,
}

#[derive(Deserialize)]
struct Request {
    id: String,
    provider: Provider,
    action: Action,
}

#[derive(Serialize, Debug)]
struct Window {
    id: String,
    title: String,
    used: f64,
    reset: Option<i64>,
    derived: bool,
}

fn iso(v: &Value) -> Result<Option<i64>> {
    if v.is_null() {
        return Ok(None);
    }
    DateTime::parse_from_rfc3339(v.as_str().ok_or(FORMAT)?)
        .map(|dt| Some(dt.timestamp()))
        .map_err(|_| FORMAT)
}

fn window(id: String, title: String, used: f64, reset: Option<i64>) -> Result<Window> {
    if !used.is_finite() || used < 0.0 || reset.is_some_and(|ts| !(1..=253402300799).contains(&ts))
    {
        return Err(FORMAT);
    }
    Ok(Window {
        id,
        title,
        used,
        reset,
        derived: false,
    })
}

fn codex(data: &Value) -> Result<Vec<Window>> {
    let limits = data["rateLimitsByLimitId"]
        .get("codex")
        .unwrap_or(&data["rateLimits"]);
    if !limits.is_object() || (!limits["limitId"].is_null() && limits["limitId"] != "codex") {
        return Err(FORMAT);
    }
    let mut result = vec![];
    for key in ["primary", "secondary"] {
        let w = &limits[key];
        if w.is_null() {
            continue;
        }
        let minutes = w["windowDurationMins"]
            .as_i64()
            .filter(|m| (1..=525600).contains(m))
            .ok_or(FORMAT)?;
        let (id, title) = quota_identity(minutes);
        if result.iter().any(|w: &Window| w.id == id) {
            return Err(FORMAT);
        }
        let reset = serde_json::from_value(w["resetsAt"].clone()).map_err(|_| FORMAT)?;
        result.push(window(
            id,
            title,
            w["usedPercent"].as_f64().ok_or(FORMAT)?,
            reset,
        )?);
    }
    Ok(result)
}

fn claude(doc: &Value, time: i64) -> Result<(Vec<Window>, i64)> {
    let cached = &doc["cachedUsageUtilization"];
    let id = doc["oauthAccount"]["accountUuid"]
        .as_str()
        .filter(|s| !s.is_empty())
        .ok_or(AUTH)?;
    if cached["accountUuid"] != id {
        return Err("no_data");
    }
    let observed = cached["fetchedAtMs"]
        .as_f64()
        .filter(|n| *n >= 0.0)
        .ok_or(FORMAT)? as i64;
    let age = time - observed;
    if !(-30_000..=300_000).contains(&age) {
        return Err("stale");
    }
    let mut result = vec![];
    for (key, title) in [
        ("five_hour", "5 小时窗口"),
        ("seven_day", "周窗口"),
        ("seven_day_opus", "Opus 周窗口"),
        ("seven_day_sonnet", "Sonnet 周窗口"),
    ] {
        let w = &cached["utilization"][key];
        if w.is_null() || w["utilization"].is_null() {
            continue;
        }
        result.push(window(
            key.into(),
            title.into(),
            w["utilization"].as_f64().ok_or(FORMAT)?,
            iso(&w["resets_at"])?,
        )?);
    }
    Ok((result, observed))
}

// Grok Build ACP extension, xai-grok-shell/src/extensions/billing.rs.
fn grok(data: &Value) -> Result<Vec<Window>> {
    let c = &data["config"];
    if c.is_null() {
        return Err("no_data");
    }
    let period = &c["currentPeriod"];
    let (id, title) = match period["type"].as_str() {
        Some("USAGE_PERIOD_TYPE_WEEKLY") => ("week", "周窗口"),
        Some("USAGE_PERIOD_TYPE_MONTHLY") => ("month", "月窗口"),
        _ => ("period", "订阅额度"),
    };
    let used = if c["creditUsagePercent"].is_null() {
        let limit = c["monthlyLimit"]["val"]
            .as_u64()
            .filter(|n| *n > 0)
            .ok_or(FORMAT)?;
        100.0 * c["used"]["val"].as_u64().ok_or(FORMAT)? as f64 / limit as f64
    } else {
        c["creditUsagePercent"].as_f64().ok_or(FORMAT)?
    };
    let reset = if period["end"].is_null() {
        &c["billingPeriodEnd"]
    } else {
        &period["end"]
    };
    let mut result = window(id.into(), title.into(), used, iso(reset)?)?;
    result.derived = c["creditUsagePercent"].is_null();
    Ok(vec![result])
}

fn private_dir(dir: &Path) -> Result<()> {
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(dir)
        .map_err(|_| IO)?;
    let meta = dir.symlink_metadata().map_err(|_| IO)?;
    if !meta.is_dir()
        || meta.permissions().mode() & 0o077 != 0
        || dir.canonicalize().map_err(|_| IO)? != dir
    {
        return Err(IO);
    }
    Ok(())
}

struct Profile {
    exe: PathBuf,
    home: PathBuf,
    config: PathBuf,
    variable: Option<&'static str>,
}

fn executable(root: &Path, tool: &str) -> Result<PathBuf> {
    [
        "/opt/homebrew/bin",
        "/usr/local/bin",
        ".local/bin",
        ".bun/bin",
    ]
    .into_iter()
    .map(|dir| root.join(dir).join(tool))
    .find(|p| p.is_file())
    .ok_or("missing_cli")
}

impl Request {
    fn profile(&self, root: &Path) -> Result<Profile> {
        if self.id.len() != 32
            || !self
                .id
                .bytes()
                .all(|c| c.is_ascii_hexdigit() && !c.is_ascii_uppercase())
        {
            return Err("invalid_command");
        }
        let (tool, var) = match self.provider {
            Provider::Codex => ("codex", "CODEX_HOME"),
            Provider::Claude => ("claude", "CLAUDE_CONFIG_DIR"),
            Provider::Grok => ("grok", "GROK_HOME"),
        };
        let exe = executable(root, tool)?;
        let base = root.join("Library/Application Support/TokenTray/Accounts");
        let home = base.join(format!("{}-{}", tool, self.id));
        let config = home.join(format!(".{tool}"));
        for dir in [&base, &home, &config] {
            private_dir(dir)?;
        }
        Ok(Profile {
            exe,
            home,
            config,
            variable: Some(var),
        })
    }

    fn run(&self, root: &Path) -> Result<Value> {
        self.execute(&self.profile(root)?)
    }

    fn execute(&self, profile: &Profile) -> Result<Value> {
        if profile.variable.is_none() && self.action != Action::Refresh {
            return Err("invalid_command");
        }
        match self.action {
            Action::Login => {
                let args: &[&str] = if self.provider == Provider::Claude {
                    &["auth", "login", "--claudeai"]
                } else {
                    &["login"]
                };
                profile
                    .run(args, None, 180)
                    .map_err(|err| if err == NETWORK { "login_failed" } else { err })?;
                return Ok(json!({"status":"connected"}));
            }
            Action::Logout => {
                let args: &[&str] = if self.provider == Provider::Claude {
                    &["auth", "logout"]
                } else {
                    &["logout"]
                };
                profile.run(args, None, 20)?;
                return Ok(json!({"status":"disconnected"}));
            }
            Action::Refresh => {}
        }
        let (windows, observed) = match self.provider {
            Provider::Codex => (
                codex(&profile.run(&["app-server"], Some(&self.provider), 25)?)?,
                now(),
            ),
            Provider::Grok => (
                grok(&profile.run(&["agent", "stdio"], Some(&self.provider), 25)?)?,
                now(),
            ),
            Provider::Claude => {
                let status = profile.run(&["auth", "status", "--json"], None, 12)?;
                if status["loggedIn"] != true {
                    return Err(AUTH);
                }
                if status["authMethod"]
                    .as_str()
                    .is_some_and(|method| method != "claude.ai")
                {
                    return Err("no_data");
                }
                if status["configDirectory"]
                    .as_str()
                    .is_some_and(|s| Path::new(s) != profile.config)
                {
                    return Err(IO);
                }
                profile.run(
                    &[
                        "-p",
                        "/usage",
                        "--output-format",
                        "json",
                        "--tools",
                        "",
                        "--strict-mcp-config",
                        "--setting-sources",
                        "",
                        "--no-session-persistence",
                    ],
                    None,
                    25,
                )?;
                let dir = if profile.variable.is_some() {
                    &profile.config
                } else {
                    &profile.home
                };
                let f = open(&dir.join(".claude.json")).map_err(|_| IO)?;
                if !f.metadata().map_err(|_| IO)?.is_file() {
                    return Err(IO);
                }
                claude(
                    &serde_json::from_reader(f.take(MAX)).map_err(|_| FORMAT)?,
                    now(),
                )?
            }
        };
        if windows.is_empty() {
            return Err("no_data");
        }
        Ok(json!({"status":"ok","windows":windows,"observed_at":observed,"fetched_at":now()}))
    }
}

impl Profile {
    fn run(&self, args: &[&str], rpc: Option<&Provider>, timeout: u64) -> Result<Value> {
        let mut command = Command::new(&self.exe);
        command
            .args(args)
            .current_dir(&self.home)
            .env_clear()
            .env("PATH", "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin")
            .env("HOME", &self.home);
        // Claude Code uses USER to locate the macOS Keychain entry for its config directory.
        if let Some(user) = std::env::var_os("USER").or_else(|| std::env::var_os("LOGNAME")) {
            command.env("USER", user);
        }
        if let Some(variable) = self.variable {
            command.env(variable, &self.config);
        }
        let mut child = command
            .stdin(if rpc.is_some() {
                Stdio::piped()
            } else {
                Stdio::null()
            })
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|_| IO)?;
        let result = exchange(
            &mut child,
            rpc,
            timeout,
            args == ["auth", "status", "--json"],
        );
        // The CLI servers keep stdin open indefinitely.
        let _ = child.kill();
        let _ = child.wait();
        result
    }
}

fn exchange(
    child: &mut std::process::Child,
    rpc: Option<&Provider>,
    timeout: u64,
    status: bool,
) -> Result<Value> {
    let start = Instant::now();
    let limit = Duration::from_secs(timeout);
    let send = |msg: Value| writeln!(child.stdin.as_ref().ok_or(IO)?, "{msg}").map_err(|_| IO);
    if let Some(provider) = rpc {
        let client =
            json!({"name":"tokentray","title":"TokenTray","version":env!("CARGO_PKG_VERSION")});
        let params = if *provider == Provider::Codex {
            json!({"clientInfo":client})
        } else {
            json!({"protocolVersion":1,"clientCapabilities":{},"clientInfo":client})
        };
        send(json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":params}))?;
    }
    let mut stdout = child.stdout.take().ok_or(IO)?;
    let mut fd = libc::pollfd {
        fd: stdout.as_raw_fd(),
        events: libc::POLLIN,
        revents: 0,
    };
    let mut bytes = vec![];
    let mut consumed = 0;
    let mut expected = 1;
    loop {
        let remaining = limit.checked_sub(start.elapsed()).ok_or("timeout")?;
        // SAFETY: stdout owns the descriptor for the duration of this poll.
        let ready = unsafe { libc::poll(&mut fd, 1, remaining.as_millis() as i32) };
        if ready == 0 {
            return Err("timeout");
        }
        if ready < 0 {
            if std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            return Err(IO);
        }
        let mut chunk = [0u8; 8192];
        let n = stdout.read(&mut chunk).map_err(|_| IO)?;
        if n == 0 {
            break;
        }
        bytes.extend_from_slice(&chunk[..n]);
        if bytes.len() > MAX as usize {
            return Err(FORMAT);
        }
        let Some(provider) = rpc else {
            continue;
        };
        while let Some(n) = bytes[consumed..].iter().position(|&c| c == b'\n') {
            let line = &bytes[consumed..consumed + n];
            consumed += n + 1;
            let Ok(mut msg) = serde_json::from_slice::<Value>(line) else {
                continue;
            };
            if msg["id"] != expected || msg.get("method").is_some() {
                continue;
            }
            if let Some(error) = msg.get("error") {
                let text = error["message"].as_str().unwrap_or("").to_ascii_lowercase();
                return Err(
                    if (*provider == Provider::Grok && error["code"] == -32000)
                        || [
                            "401",
                            "403",
                            "login",
                            "log in",
                            "authentication",
                            "unauthorized",
                            "expired",
                        ]
                        .iter()
                        .any(|s| text.contains(s))
                    {
                        "session_expired"
                    } else if text.contains("429") {
                        "rate_limited"
                    } else if error["code"] == -32601 {
                        FORMAT
                    } else {
                        NETWORK
                    },
                );
            }
            let result = &msg["result"];
            if !result.is_object() {
                return Err(FORMAT);
            }
            match (provider, expected) {
                (Provider::Codex, 1) => {
                    send(json!({"jsonrpc":"2.0","method":"initialized"}))?;
                    send(
                        json!({"jsonrpc":"2.0","id":2,"method":"account/read","params":{"refreshToken":false}}),
                    )?;
                }
                (Provider::Codex, 2) => {
                    if result["account"].is_null() {
                        return Err(AUTH);
                    }
                    if result["account"]["type"] != "chatgpt" {
                        return Err("no_data");
                    }
                    send(
                        json!({"jsonrpc":"2.0","id":3,"method":"account/rateLimits/read","params":{}}),
                    )?;
                }
                (Provider::Grok, 1) => {
                    send(json!({"jsonrpc":"2.0","id":2,"method":"_x.ai/billing","params":{}}))?
                }
                _ => return Ok(msg["result"].take()),
            }
            expected += 1;
        }
    }
    while start.elapsed() < limit {
        if let Some(exit) = child.try_wait().map_err(|_| IO)? {
            if status {
                return serde_json::from_slice(&bytes).map_err(|_| FORMAT);
            }
            if rpc.is_some() || !exit.success() {
                return Err(NETWORK);
            }
            return Ok(Value::Null);
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    Err("timeout")
}

pub fn handle(bytes: &[u8]) -> Value {
    let result = serde_json::from_slice::<Request>(bytes)
        .map_err(|_| "invalid_command")
        .and_then(|req| req.run(&std::env::home_dir().ok_or(IO)?));
    result.unwrap_or_else(|status| json!({"status":status}))
}
