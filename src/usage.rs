// Only normalized counters, opaque identities and scan checkpoints leave the log reader.
use crate::model::{Health, MINUTE};
use agents::AGENTS;
use ring::digest::{SHA256, digest};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{collections::HashMap, path::Path};

mod agents;
mod js;
mod pricing;
mod store;
#[cfg(test)]
mod tests;

const HOUR: i64 = 60 * MINUTE;
const HOURS: [i64; 6] = [1, 3, 7, 24, 168, 720];
const RETENTION: i64 = HOURS[HOURS.len() - 1] * HOUR;

fn bucket_count(hours: i64) -> usize {
    match hours {
        1 | 3 => 12,
        7 => 14,
        24 => 24,
        _ => (hours / 24) as usize,
    }
}
type Parts = [u64; 4]; // fresh input, cache read, output, cache write
type Key = [u8; 32];

fn key(bytes: &[u8]) -> Key {
    digest(&SHA256, bytes).as_ref().try_into().unwrap()
}

fn hex(bytes: &[u8]) -> String {
    use std::fmt::Write;
    let mut text = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        let _ = write!(text, "{byte:02x}");
    }
    text
}

pub const CODEX_ID: &str = "codex-rollout";

struct Agent {
    id: &'static str,
    label: &'static str,
    source: &'static str,
    meta: agents::UsageMeta,
}

pub type Histories = HashMap<&'static str, Result<History, Health>>;

pub fn agent_id(id: &str) -> Option<&'static str> {
    AGENTS
        .iter()
        .find(|agent| agent.id == id)
        .map(|agent| agent.id)
}

pub fn read(home: Option<&Path>, now: i64, only: Option<&str>) -> Histories {
    let mut cache = None;
    AGENTS
        .iter()
        .filter(|a| only.is_none_or(|id| id == a.id))
        .map(|agent| {
            let result = home.ok_or(Health::ReadError).and_then(|home| {
                if let Some(config) = agent.sqlite() {
                    return agents::sqlite(home, agent, config, now);
                }
                agent.jsonl().ok_or(Health::ReadError)?;
                let db = cache
                    .get_or_insert_with(|| store::open(home))
                    .as_mut()
                    .map_err(|e| *e)?;
                store::sync(db, home, agent, now)
            });
            (agent.id, result)
        })
        .collect()
}

struct Event {
    id: Key,
    at: i64,
    models: Vec<Model>,
    complete: bool,
}

#[derive(Serialize, Deserialize)]
struct Model {
    name: String,
    parts: Parts,
    #[serde(default)]
    hour_writes: u64,
    ticks: Option<u64>,
}

fn model_name(raw: Option<&str>) -> String {
    raw.filter(|s| {
        s.len() <= 80
            && [
                "gpt-",
                "claude-",
                "grok-",
                "o3",
                "o4-",
                "glm-",
                "minimax-",
                "deepseek-",
                "mimo-",
                "gemini-",
                "qwen-",
                "kimi-",
            ]
            .iter()
            .any(|prefix| {
                s.get(..prefix.len())
                    .is_some_and(|p| p.eq_ignore_ascii_case(prefix))
            })
            && s.bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
    })
    .unwrap_or("unknown")
    .to_owned()
}

fn event_from_value(value: Value) -> Result<Event, Health> {
    let object = value.as_object().ok_or(Health::SchemaChanged)?;
    let id_value = object
        .get("id")
        .filter(|value| !value.is_null())
        .ok_or(Health::SchemaChanged)?;
    let at = object
        .get("at")
        .and_then(Value::as_i64)
        .ok_or(Health::SchemaChanged)?;
    let complete = match object.get("complete") {
        None => true,
        Some(value) => value.as_bool().ok_or(Health::SchemaChanged)?,
    };
    let models = object
        .get("models")
        .and_then(Value::as_array)
        .filter(|models| !models.is_empty() && models.len() <= 64)
        .ok_or(Health::SchemaChanged)?;
    let mut parsed = Vec::with_capacity(models.len());
    for model in models {
        let model = model.as_object().ok_or(Health::SchemaChanged)?;
        let values = model
            .get("parts")
            .and_then(Value::as_array)
            .filter(|parts| parts.len() == 4)
            .ok_or(Health::SchemaChanged)?;
        let mut parts = [0u64; 4];
        for (slot, value) in parts.iter_mut().zip(values) {
            *slot = value.as_u64().ok_or(Health::SchemaChanged)?;
        }
        let hour_writes = match model.get("hour_writes") {
            None | Some(Value::Null) => 0,
            Some(value) => value.as_u64().ok_or(Health::SchemaChanged)?,
        };
        if hour_writes > parts[3] {
            return Err(Health::SchemaChanged);
        }
        let ticks = match model.get("ticks") {
            None | Some(Value::Null) => None,
            Some(Value::Number(number)) => Some(number.as_u64().ok_or(Health::SchemaChanged)?),
            Some(Value::String(text)) => {
                Some(text.parse::<u64>().map_err(|_| Health::SchemaChanged)?)
            }
            Some(_) => return Err(Health::SchemaChanged),
        };
        parsed.push(Model {
            name: model_name(model.get("name").and_then(Value::as_str)),
            parts,
            hour_writes,
            ticks,
        });
    }
    Ok(Event {
        id: key(&serde_json::to_vec(id_value).map_err(|_| Health::SchemaChanged)?),
        at,
        models: parsed,
        complete,
    })
}

pub struct History {
    samples: Vec<(i64, Vec<Model>)>,
    fetched_at: i64,
}

impl History {
    fn window(&self, now: i64, hours: i64) -> Result<Value, Health> {
        let start = now - hours * HOUR;
        let count = bucket_count(hours);
        let interval = hours * HOUR / count as i64;
        let mut buckets = vec![0u64; count];
        let mut parts = [0u64; 4];
        let mut total = 0u64;
        let mut first_observed_at: Option<i64> = None;
        let mut observed_at = None;
        let mut by_model = std::collections::BTreeMap::new();
        for &(stamp, ref models) in &self.samples {
            if stamp <= start || stamp > now {
                continue;
            }
            let bucket = ((stamp - start - 1) / interval) as usize;
            for model in models {
                let delta = model.parts;
                let (count, cost) = by_model.entry(&model.name).or_insert((0u64, Some(0u128)));
                for i in 0..4 {
                    total = total.checked_add(delta[i]).ok_or(Health::SchemaChanged)?;
                    *count += delta[i];
                    parts[i] += delta[i];
                    buckets[bucket] += delta[i];
                }
                let price = model
                    .ticks
                    .map(u128::from)
                    .or_else(|| pricing::estimate(&model.name, delta, model.hour_writes));
                *cost = cost.and_then(|sum| sum.checked_add(price?));
            }
            first_observed_at = Some(first_observed_at.map_or(stamp, |t| t.min(stamp)));
            observed_at = observed_at.max(Some(stamp));
        }
        let mut rows: Vec<_> = by_model.into_iter().collect();
        rows.sort_by_key(|(_, (count, _))| std::cmp::Reverse(*count));
        let mut subtotal = None;
        let mut partial = false;
        let models: Vec<_> = rows
            .into_iter()
            .map(|(name, (tokens, cost))| {
                if let Some(ticks) = cost {
                    *subtotal.get_or_insert(0u128) += ticks;
                } else {
                    partial = true;
                }
                json!({"name":name,"tokens":tokens,"estimated_usd":cost.map(pricing::usd)})
            })
            .collect();
        Ok(json!({
            "hours": hours, "models": models, "estimated_usd": subtotal.map(pricing::usd),
            "partial": partial, "total": total, "buckets": buckets,
            "first_observed_at": first_observed_at, "observed_at": observed_at,
            "uncached": parts[0], "cached": parts[1], "output": parts[2], "cache_write": parts[3]
        }))
    }
}

pub fn view(histories: &Histories, now: i64) -> Vec<Value> {
    AGENTS
        .iter()
        .map(|agent| {
            let history = histories.get(agent.id).unwrap_or(&Err(Health::NoData));
            let result = history.as_ref().map_err(|e| *e).and_then(|h| {
                let windows = HOURS
                    .into_iter()
                    .map(|hours| h.window(now, hours))
                    .collect::<Result<Vec<_>, _>>()?;
                Ok(json!({"fetched_at":h.fetched_at,"windows":windows}))
            });
            let mut source = result.unwrap_or_else(|error| json!({"error":error,"windows":[]}));
            source["source"] = json!(agent.id);
            source["label"] = json!(agent.label);
            source
        })
        .collect()
}

// Keep the v4 Codex-rooted projection for clients that validate its exact shape.
pub fn legacy(sources: &[Value]) -> Value {
    let project = |id: &str| {
        let mut source = sources.iter().find(|s| s["source"] == id)?.clone();
        if let Some(windows) = source["windows"].as_array_mut().filter(|w| w.len() > 2) {
            let extended = windows.split_off(2);
            source["extended_windows"] = Value::Array(extended);
        }
        Some(source)
    };
    let mut codex = project(CODEX_ID).unwrap_or(Value::Null);
    codex["other_sources"] = Value::Array(
        ["claude-code", "grok-build"]
            .into_iter()
            .filter_map(project)
            .collect(),
    );
    codex
}
