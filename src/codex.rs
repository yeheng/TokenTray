use crate::model::{Health, MINUTE, Measure, Observation, quota_identity};
use chrono::DateTime;
use serde::Deserialize;
use std::{
    fs::OpenOptions,
    io::{Read, Seek, SeekFrom},
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
    time::SystemTime,
};
use walkdir::WalkDir;

#[derive(Deserialize)]
struct Limits {
    primary: Option<Window>,
    secondary: Option<Window>,
}
#[derive(Deserialize)]
struct Window {
    window_minutes: i64,
    used_percent: f64,
    resets_at: i64,
}

fn event(line: &[u8]) -> Result<Option<(i64, serde_json::Value)>, Health> {
    const TAG: &[u8] = br#""rate_limits""#;
    const EVENT: &[u8] = br#""token_count""#;
    if !line.windows(TAG.len()).any(|s| s == TAG)
        && !(line.contains(&b'\\') && line.windows(EVENT.len()).any(|s| s == EVENT))
    {
        return Ok(None);
    }
    // A writer can still be appending the last line.
    let Ok(mut raw) = serde_json::from_slice::<serde_json::Value>(line) else {
        return Ok(None);
    };
    if raw["type"] != "event_msg" || raw["payload"]["type"] != "token_count" {
        return Ok(None);
    }
    let Some(limits) = raw
        .get_mut("payload")
        .and_then(|p| p.get_mut("rate_limits"))
        .map(serde_json::Value::take)
    else {
        return Ok(None);
    };
    if limits.is_null() || (!limits["limit_id"].is_null() && limits["limit_id"] != "codex") {
        return Ok(None);
    }
    if limits.is_object() && limits["primary"].is_null() && limits["secondary"].is_null() {
        return Ok(None);
    }
    let timestamp = raw["timestamp"].as_str().ok_or(Health::SchemaChanged)?;
    let observed_at = DateTime::parse_from_rfc3339(timestamp)
        .map_err(|_| Health::SchemaChanged)?
        .timestamp_millis();
    Ok(Some((observed_at, limits)))
}

fn observation(
    observed_at: i64,
    limits: serde_json::Value,
    now: i64,
) -> Result<Observation, Health> {
    use Health::SchemaChanged;
    let limits: Limits = serde_json::from_value(limits).map_err(|_| SchemaChanged)?;
    if observed_at < 0 || observed_at > now + 5 * MINUTE {
        return Err(SchemaChanged);
    }
    let mut measures = vec![];
    for w in [limits.primary, limits.secondary].into_iter().flatten() {
        let minutes = w.window_minutes;
        let used = w.used_percent;
        let resets_at = w.resets_at.checked_mul(1000).ok_or(SchemaChanged)?;
        if !matches!(minutes, 300 | 10080)
            || !used.is_finite()
            || used < 0.
            || resets_at <= 0
            || resets_at > observed_at + minutes * MINUTE
        {
            return Err(SchemaChanged);
        }
        let (id, title) = quota_identity(minutes);
        measures.push(Measure::Quota {
            id,
            title,
            minutes,
            used,
            resets_at: Some(resets_at),
            observed_at,
            confidence: "reported",
        });
    }
    if let [
        Measure::Quota { minutes: a, .. },
        Measure::Quota { minutes: b, .. },
    ] = measures.as_slice()
    {
        if a == b {
            return Err(SchemaChanged);
        }
        if a > b {
            measures.reverse()
        }
    }
    Ok(Observation { measures })
}

pub fn rollouts(root: &Path) -> Result<Vec<(SystemTime, PathBuf)>, Health> {
    if !root.try_exists().map_err(|_| Health::ReadError)? {
        return Err(Health::NoData);
    }
    let mut files = vec![];
    for entry in WalkDir::new(root).follow_root_links(false).max_depth(4) {
        let entry = entry.map_err(|_| Health::ReadError)?;
        let name = entry.file_name().to_string_lossy();
        if entry.file_type().is_file() && name.starts_with("rollout-") && name.ends_with(".jsonl") {
            let modified = entry
                .metadata()
                .map_err(|_| Health::ReadError)?
                .modified()
                .map_err(|_| Health::ReadError)?;
            files.push((modified, entry.into_path()));
        }
    }
    files.sort_unstable_by_key(|entry| std::cmp::Reverse(entry.0));
    Ok(files)
}

pub fn open(path: &Path) -> Result<std::fs::File, Health> {
    OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW_ANY | libc::O_NONBLOCK)
        .open(path)
        .map_err(|_| Health::ReadError)
}

pub fn read(root: &Path, now: i64) -> Result<Observation, Health> {
    let files = rollouts(root)?;
    let mut latest: Option<(i64, serde_json::Value)> = None;
    // shortcut: scan 12 recent tails, add an index if long quiet sessions hide valid events.
    const TAIL: u64 = 2 * 1024 * 1024;
    let mut bytes = Vec::new();
    for (_, file) in files.into_iter().take(12) {
        let mut f = open(&file)?;
        let size = f.metadata().map_err(|_| Health::ReadError)?.len();
        let offset = size.saturating_sub(TAIL);
        f.seek(SeekFrom::Start(offset))
            .map_err(|_| Health::ReadError)?;
        bytes.clear();
        f.take(TAIL)
            .read_to_end(&mut bytes)
            .map_err(|_| Health::ReadError)?;
        let mut lines = bytes.split(|&b| b == b'\n');
        if offset != 0 {
            lines.next();
        }
        for line in lines.rev() {
            if let Some(candidate) = event(line)? {
                if latest.as_ref().is_none_or(|v| candidate.0 > v.0) {
                    latest = Some(candidate);
                }
                break;
            }
        }
    }
    let (timestamp, limits) = latest.ok_or(Health::NoData)?;
    observation(timestamp, limits, now)
}
