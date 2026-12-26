use super::*;
use crate::script::ScriptError;
use std::sync::LazyLock;

const SCRIPTS: &[&str] = &[
    include_str!("../../scripts/usage/codex.js"),
    include_str!("../../scripts/usage/claude-code.js"),
    include_str!("../../scripts/usage/grok-build.js"),
    include_str!("../../scripts/usage/pi.js"),
    include_str!("../../scripts/usage/mcode.js"),
    include_str!("../../scripts/usage/zcode.js"),
];

pub(super) static AGENTS: LazyLock<Vec<Agent>> = LazyLock::new(|| {
    SCRIPTS
        .iter()
        .map(|source| Agent::load(source).expect("invalid built-in usage script"))
        .collect()
});

#[derive(Deserialize, Clone)]
#[serde(deny_unknown_fields)]
pub(super) struct UsageMeta {
    pub id: String,
    pub label: String,
    pub version: u32,
    pub reader: ReaderMeta,
}

#[derive(Deserialize, Clone)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
pub(super) enum ReaderMeta {
    Jsonl(JsonlMeta),
    Sqlite(SqliteMeta),
}

#[derive(Deserialize, Clone)]
#[serde(deny_unknown_fields)]
pub(super) struct JsonlMeta {
    pub(super) roots: Vec<String>,
    pub(super) files: FileMatch,
    pub(super) tags: Tags,
    pub(super) pick: Vec<String>,
    pub(super) time: String,
    #[serde(default)]
    pub(super) retain_old: Option<RetainOld>,
    #[serde(default)]
    pub replace_partial: bool,
}

#[derive(Deserialize, Clone)]
#[serde(deny_unknown_fields)]
pub(super) struct FileMatch {
    #[serde(default)]
    prefix: Option<String>,
    #[serde(default)]
    suffix: Option<String>,
    #[serde(default)]
    exact: Option<String>,
}

impl FileMatch {
    pub(super) fn matches(&self, name: &str) -> bool {
        self.exact.as_ref().is_none_or(|value| name == value)
            && self
                .prefix
                .as_ref()
                .is_none_or(|value| name.starts_with(value))
            && self
                .suffix
                .as_ref()
                .is_none_or(|value| name.ends_with(value))
    }
}

#[derive(Deserialize, Clone)]
#[serde(deny_unknown_fields)]
pub(super) struct Tags {
    #[serde(default)]
    all: Vec<String>,
    #[serde(default)]
    any: Vec<String>,
}

impl Tags {
    pub(super) fn matches(&self, line: &str) -> bool {
        (self.any.is_empty() || self.any.iter().any(|tag| line.contains(tag)))
            && self.all.iter().all(|tag| line.contains(tag))
    }
}

#[derive(Deserialize, Clone)]
#[serde(deny_unknown_fields)]
pub(super) struct RetainOld {
    pub(super) path: String,
    pub(super) equals: String,
}

#[derive(Deserialize, Clone)]
#[serde(deny_unknown_fields)]
pub(super) struct SqliteMeta {
    pub path: String,
    pub query: String,
}

impl Agent {
    pub(super) fn load(source: &'static str) -> Result<Self, ScriptError> {
        let value = crate::script::run(source, 0, "meta", None)?.ok_or(ScriptError)?;
        let meta: UsageMeta = serde_json::from_value(value).map_err(|_| ScriptError)?;
        validate_meta(&meta)?;
        let id: &'static str = Box::leak(meta.id.clone().into_boxed_str());
        let label: &'static str = Box::leak(meta.label.clone().into_boxed_str());
        Ok(Self {
            id,
            label,
            source,
            meta,
        })
    }

    pub(super) fn jsonl(&self) -> Option<&JsonlMeta> {
        match &self.meta.reader {
            ReaderMeta::Jsonl(config) => Some(config),
            ReaderMeta::Sqlite(_) => None,
        }
    }

    pub(super) fn sqlite(&self) -> Option<&SqliteMeta> {
        match &self.meta.reader {
            ReaderMeta::Sqlite(config) => Some(config),
            ReaderMeta::Jsonl(_) => None,
        }
    }
}

fn valid_id(text: &str) -> bool {
    let mut bytes = text.bytes();
    bytes.next().is_some_and(|b| b.is_ascii_lowercase())
        && text.len() <= 64
        && bytes.all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
}

fn relative_path(text: &str) -> bool {
    !text.is_empty()
        && text.len() <= 128
        && !text.starts_with('/')
        && !text
            .split('/')
            .any(|part| part.is_empty() || part == "." || part == "..")
}

fn pointer(text: &str) -> bool {
    text.len() > 1
        && text.len() <= 128
        && text.starts_with('/')
        && text[1..].split('/').all(|part| !part.is_empty())
}

fn valid_pattern(text: &str) -> bool {
    !text.is_empty() && text.len() <= 64
}

fn validate_meta(meta: &UsageMeta) -> Result<(), ScriptError> {
    if !valid_id(&meta.id) || meta.version == 0 {
        return Err(ScriptError);
    }
    if meta.label.trim().is_empty()
        || meta.label.chars().count() > 40
        || meta.label.chars().any(char::is_control)
    {
        return Err(ScriptError);
    }
    match &meta.reader {
        ReaderMeta::Jsonl(config) => {
            if config.roots.is_empty()
                || config.roots.len() > 8
                || !config.roots.iter().all(|root| relative_path(root))
            {
                return Err(ScriptError);
            }
            let files = &config.files;
            if files.prefix.is_none() && files.suffix.is_none() && files.exact.is_none() {
                return Err(ScriptError);
            }
            if files
                .prefix
                .iter()
                .chain(&files.suffix)
                .chain(&files.exact)
                .any(|part| !valid_pattern(part))
            {
                return Err(ScriptError);
            }
            if config.tags.all.is_empty() && config.tags.any.is_empty() {
                return Err(ScriptError);
            }
            if config.tags.all.len() + config.tags.any.len() > 16
                || config
                    .tags
                    .all
                    .iter()
                    .chain(&config.tags.any)
                    .any(|tag| !valid_pattern(tag))
            {
                return Err(ScriptError);
            }
            if config.pick.is_empty() || config.pick.len() > 128 {
                return Err(ScriptError);
            }
            if !config.pick.iter().all(|path| pointer(path)) || !pointer(&config.time) {
                return Err(ScriptError);
            }
            if let Some(retain) = &config.retain_old
                && (!pointer(&retain.path) || !valid_pattern(&retain.equals))
            {
                return Err(ScriptError);
            }
        }
        ReaderMeta::Sqlite(config) => {
            if !relative_path(&config.path) {
                return Err(ScriptError);
            }
            let query = config.query.trim();
            if query.len() > 2048
                || !query
                    .get(..7)
                    .is_some_and(|prefix| prefix.eq_ignore_ascii_case("select "))
                || query.contains([';', '\0'])
                || query.contains("--")
                || query.contains("/*")
            {
                return Err(ScriptError);
            }
        }
    }
    Ok(())
}

pub(super) fn sqlite(
    home: &Path,
    agent: &Agent,
    config: &SqliteMeta,
    now: i64,
) -> Result<History, Health> {
    use rusqlite::{Connection, OpenFlags, params, types::ValueRef};
    let path = home.join(&config.path);
    let mut samples = Vec::new();
    let history = |samples: Vec<_>| History {
        samples: samples.into(),
        revision: None,
        fetched_at: now,
    };
    if !path.try_exists().map_err(|_| Health::ReadError)? {
        return Ok(history(samples));
    }
    if !path.is_file() || path.canonicalize().map_err(|_| Health::ReadError)? != path {
        return Err(Health::ReadError);
    }
    let db = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NOFOLLOW,
    )?;
    db.busy_timeout(std::time::Duration::from_millis(500))?;
    db.execute_batch("PRAGMA trusted_schema=OFF; PRAGMA query_only=ON;")?;
    let mut stmt = db
        .prepare(&config.query)
        .map_err(|_| Health::SchemaChanged)?;
    let names: Vec<String> = stmt.column_names().into_iter().map(str::to_owned).collect();
    let decoder = js::Decoder::new(agent.source, now).map_err(|_| Health::SchemaChanged)?;
    let mut rows = stmt.query(params![now - RETENTION, now])?;
    let mut state = json!({});
    let context = json!({"file": null, "parent": null, "offset": 0, "now": now});
    while let Some(row) = rows.next()? {
        let mut object = serde_json::Map::new();
        for (index, name) in names.iter().enumerate() {
            let value = match row.get_ref(index)? {
                ValueRef::Null => Value::Null,
                ValueRef::Integer(value) => json!(value),
                ValueRef::Real(value) if value.is_finite() => json!(value),
                ValueRef::Real(_) | ValueRef::Blob(_) => return Err(Health::SchemaChanged),
                ValueRef::Text(bytes) => Value::String(
                    std::str::from_utf8(bytes)
                        .map_err(|_| Health::SchemaChanged)?
                        .to_owned(),
                ),
            };
            object.insert(name.clone(), value);
        }
        let (next, event) = decoder
            .decode(&state, &Value::Object(object), &context)
            .map_err(|_| Health::SchemaChanged)?;
        state = next;
        if let Some(event) = event {
            let event = event_from_value(event)?;
            samples.push((event.at, event.models));
        }
    }
    Ok(history(samples))
}
