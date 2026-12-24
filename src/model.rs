use rust_decimal::Decimal;
use serde::Serialize;
use serde_json::{Value, json};

pub const VERSION: u32 = 4;
pub const MINUTE: i64 = 60_000;

#[derive(Debug, Clone, Copy, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Health {
    NoData,
    AuthRequired,
    SessionExpired,
    NetworkError,
    ReadError,
    SchemaChanged,
    RateLimited,
    ScriptError,
    Ok,
}

impl Health {
    fn message(self) -> &'static str {
        match self {
            Self::NoData => "暂无可用数据",
            Self::AuthRequired => "需要凭证或登录",
            Self::SessionExpired => "登录已过期，请重新登录",
            Self::NetworkError => "查询失败，请检查网络",
            Self::ReadError => "无法读取本地记录",
            Self::SchemaChanged => "数据格式异常，已隐藏数值",
            Self::RateLimited => "请求过于频繁，请稍后再试",
            Self::ScriptError => "脚本出错，已停止更新",
            Self::Ok => "",
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum Measure {
    Quota {
        id: String,
        title: String,
        minutes: i64,
        used: f64,
        resets_at: Option<i64>,
        observed_at: i64,
        confidence: &'static str,
    },
    Credit {
        id: String,
        title: String,
        amount: Decimal,
        currency: String,
        observed_at: i64,
        confidence: &'static str,
    },
}

impl Measure {
    pub fn observed_at(&self) -> i64 {
        match self {
            Self::Quota { observed_at, .. } | Self::Credit { observed_at, .. } => *observed_at,
        }
    }
}

#[derive(Debug, Clone)]
pub struct Observation {
    pub measures: Vec<Measure>,
}

#[derive(Debug, Clone)]
pub struct Source {
    pub id: String,
    pub kind: String,
    pub host: Option<String>,
    pub scope: String,
    pub label: String,
    pub adapter_version: u32,
    pub stale_after: i64,
    pub secret_label: Option<String>,
    pub login_url: Option<String>,
    pub login_domains: Vec<String>,
    pub console_url: Option<String>,
    pub fetching: bool,
    pub fetched_at: Option<i64>,
    pub result: Result<Observation, Health>,
}

pub struct Account {
    pub id: String,
    pub sources: Vec<Source>,
}

pub fn defaults() -> Vec<Account> {
    vec![
        Account {
            id: "codex-local".into(),
            sources: vec![Source {
                id: "codex-rollout".into(),
                kind: "local".into(),
                host: None,
                scope: "unknown".into(),
                label: "Codex · 本机日志".into(),
                adapter_version: 1,
                stale_after: 60 * MINUTE,
                secret_label: None,
                login_url: None,
                login_domains: vec![],
                console_url: None,
                fetching: false,
                fetched_at: None,
                result: Err(Health::NoData),
            }],
        },
        Account {
            id: "openrouter".into(),
            sources: vec![Source {
                id: "credits".into(),
                kind: "official".into(),
                host: Some("openrouter.ai".into()),
                scope: "unknown".into(),
                label: "OpenRouter · 官方接口".into(),
                adapter_version: 1,
                stale_after: 10 * MINUTE,
                secret_label: Some("Billing 只读密钥".into()),
                login_url: None,
                login_domains: vec![],
                console_url: Some("https://openrouter.ai/activity".into()),
                fetching: false,
                fetched_at: None,
                result: Err(Health::AuthRequired),
            }],
        },
    ]
}

pub fn quota_identity(minutes: i64) -> (String, String) {
    match minutes {
        300 => ("5h".into(), "5 小时窗口".into()),
        10080 => ("week".into(), "周窗口".into()),
        44640 => ("month".into(), "月窗口".into()),
        m if m % 1440 == 0 => (format!("{}d", m / 1440), format!("{} 天窗口", m / 1440)),
        m if m % 60 == 0 => (format!("{}h", m / 60), format!("{} 小时窗口", m / 60)),
        m => (format!("{m}m"), format!("{m} 分钟窗口")),
    }
}

fn duration(ms: i64) -> String {
    match ms / MINUTE {
        0 => "不到 1 分钟".into(),
        m @ 1..60 => format!("{m} 分钟"),
        m @ 60..1440 => format!("{} 小时 {} 分钟", m / 60, m % 60),
        m => format!("{} 天 {} 小时", m / 1440, m % 1440 / 60),
    }
}

pub fn money(amount: &Decimal, currency: &str) -> String {
    let rounded = amount.round_dp(2);
    match currency {
        "USD" => format!("${rounded:.2}"),
        "CNY" => format!("¥{rounded:.2}"),
        other => format!("{other} {rounded:.2}"),
    }
}

fn metric(measure: &Measure, account: &str, source: &Source, now: i64) -> (Value, Value) {
    let observed = measure.observed_at();
    let age = (now - observed).max(0);
    let stale = age > source.stale_after;
    let mut state = if stale { "stale" } else { "ok" };
    let mut severity = "ok";
    let mut secondary = String::new();
    let (id, title, primary, value, reset, kind, confidence) = match measure {
        Measure::Quota {
            id,
            title,
            used,
            resets_at,
            confidence,
            ..
        } => {
            if resets_at.is_some_and(|reset| now >= reset) {
                state = "no_data";
                secondary = "窗口已重置，等待新记录".into();
                (
                    id.clone(),
                    title.clone(),
                    "无数据".into(),
                    Value::Null,
                    *resets_at,
                    "quota",
                    *confidence,
                )
            } else {
                severity = if *used >= 100. {
                    "exhausted"
                } else if *used >= 90. {
                    "critical"
                } else if *used >= 70. {
                    "warn"
                } else {
                    "ok"
                };
                if let Some(reset) = resets_at {
                    secondary = format!("{}后重置", duration(reset - now));
                }
                (
                    id.clone(),
                    title.clone(),
                    format!("已用 {used}%"),
                    json!({"type":"percent","pct":used}),
                    *resets_at,
                    "quota",
                    *confidence,
                )
            }
        }
        Measure::Credit {
            id,
            title,
            amount,
            currency,
            confidence,
            ..
        } => (
            id.clone(),
            title.clone(),
            money(amount, currency),
            json!({"type":"money","currency":currency,"amount":amount.to_string()}),
            None,
            "credit",
            *confidence,
        ),
    };
    let age_label = if age < MINUTE {
        "刚刚".into()
    } else {
        format!("{}前", duration(age))
    };
    let freshness = if stale {
        format!("陈旧 · {age_label}")
    } else {
        age_label
    };
    let summary = [source.label.as_str(), title.as_str(), &primary, &secondary, &freshness]
        .into_iter()
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join("，");
    let balance = json!({
        "id": id, "kind": kind,
        "measure": value, "observed_at": observed, "resets_at": reset,
        "state": state, "severity": severity, "confidence": confidence
    });
    let widget = json!({
        "account": account, "source": source.id, "balance": id, "type": "number",
        "title": title, "state": state, "severity": severity, "primary": primary,
        "secondary": secondary, "freshness": freshness, "a11y_summary": summary
    });
    (balance, widget)
}

pub fn snapshot(accounts: &[Account], now: i64) -> Value {
    let mut widgets = vec![];
    let mut views = vec![];
    for account in accounts {
        let mut sources = vec![];
        for source in &account.sources {
            let health = source.result.as_ref().err().copied().unwrap_or(Health::Ok);
            let mut balances = vec![];
            if let Ok(obs) = &source.result {
                for measure in &obs.measures {
                    let (balance, widget) = metric(measure, &account.id, source, now);
                    balances.push(balance);
                    widgets.push(widget);
                }
            }
            sources.push(json!({
                "id": source.id, "kind": source.kind, "adapter_version": source.adapter_version,
                "label": source.label, "host": source.host, "scope": source.scope,
                "health": health, "fetching": source.fetching, "message": health.message(),
                "fetched_at": source.fetched_at, "secret_label": source.secret_label,
                "login_url": source.login_url, "login_domains": source.login_domains,
                "console_url": source.console_url, "balances": balances
            }));
        }
        views.push(json!({"id": account.id, "sources": sources}));
    }
    json!({"schema_version": VERSION, "generated_at": now, "accounts": views, "dashboard": {"widgets": widgets}})
}
