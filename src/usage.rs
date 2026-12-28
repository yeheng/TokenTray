// Only normalized counters, opaque identities and scan checkpoints leave the log reader.
use crate::model::{Health, MINUTE};
use agents::AGENTS;
use chrono::{Datelike, Local, TimeZone};
use ring::digest::{SHA256, digest};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{collections::HashMap, path::Path, sync::Arc};

mod agents;
mod js;
pub(crate) mod pricing;
use pricing::Prices;
mod store;
#[cfg(test)]
mod tests;

const HOUR: i64 = 60 * MINUTE;
const HOURS: [i64; 6] = [1, 3, 7, 24, 168, 720];
// A 31-day month can include a clock rollback.
const RETENTION: i64 = 32 * 24 * HOUR;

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

pub fn read(home: Option<&Path>, now: i64, only: Option<&str>, previous: &Histories) -> Histories {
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
                let prior = previous.get(agent.id).and_then(|h| h.as_ref().ok());
                store::sync(db, home, agent, now, prior)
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
    #[serde(default, skip_serializing_if = "Option::is_none")]
    session: Option<Key>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    subagent: Option<bool>,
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
            session: model
                .get("session")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .map(|s| key(s.as_bytes())),
            subagent: model.get("subagent").and_then(Value::as_bool),
        });
    }
    Ok(Event {
        id: key(&serde_json::to_vec(id_value).map_err(|_| Health::SchemaChanged)?),
        at,
        models: parsed,
        complete,
    })
}

#[derive(Clone)]
pub struct History {
    samples: Arc<[(i64, Vec<Model>)]>,
    revision: Option<Key>,
    fetched_at: i64,
}

fn calendar_starts(now: i64, zone: &impl TimeZone) -> Option<[Vec<i64>; 2]> {
    let today = zone.timestamp_millis_opt(now).single()?.date_naive();
    let mut days = Vec::new();
    for day in 1..=today.day() {
        let date = today.with_day(day)?;
        // Midnight can be skipped or repeated during a timezone transition.
        let start = (0..1440).find_map(|minute| {
            let local = date.and_hms_opt(minute / 60, minute % 60, 0)?;
            zone.from_local_datetime(&local).earliest()
        })?;
        days.push(start.timestamp_millis());
    }
    let hours = (*days.last()?..=now).step_by(HOUR as usize).collect();
    Some([hours, days])
}

#[derive(Default)]
struct Trend {
    parts: Vec<Parts>,
    costs: Vec<u128>,
    writes: u128,
    sessions: std::collections::HashSet<Key>,
    records: u64,
    subagent: Option<u64>,
    first: Option<i64>,
    last: Option<i64>,
}

impl Trend {
    fn new(count: usize) -> Self {
        Self {
            parts: vec![[0; 4]; count],
            costs: vec![0; count],
            ..Self::default()
        }
    }

    fn record(&mut self, stamp: i64, bucket: usize, model: &Model) {
        self.first = Some(self.first.map_or(stamp, |t| t.min(stamp)));
        self.last = self.last.max(Some(stamp));
        if let Some(id) = model.session {
            self.sessions.insert(id);
        }
        if let Some(child) = model.subagent {
            let tokens = self.subagent.get_or_insert(0);
            if child {
                *tokens += model.parts.iter().sum::<u64>();
            }
        }
        for (sum, delta) in self.parts[bucket].iter_mut().zip(model.parts) {
            *sum += delta;
        }
    }

    fn json(&self, priced: bool, rates_only: bool) -> Value {
        json!({
            "parts": self.parts,
            "costs": priced.then(|| self.costs.iter().copied().map(pricing::usd).collect::<Vec<_>>()),
            "write_usd": (priced && rates_only).then(|| pricing::usd(self.writes)),
            "records": self.records, "sessions": (!self.sessions.is_empty()).then_some(self.sessions.len()),
            "subagent": self.subagent, "first": self.first, "last": self.last
        })
    }
}

impl History {
    fn window(&self, now: i64, hours: i64, prices: &Prices) -> Result<Value, Health> {
        let start = now - hours * HOUR;
        let count = bucket_count(hours);
        let interval = hours * HOUR / count as i64;
        let mut result = self.aggregate(prices, now, count, |stamp| {
            (stamp > start).then(|| ((stamp - start - 1) / interval) as usize)
        })?;
        result["hours"] = json!(hours);
        Ok(result)
    }

    fn calendar_window(
        &self,
        now: i64,
        period: &str,
        starts: &[i64],
        prices: &Prices,
    ) -> Result<Value, Health> {
        let mut result = self.aggregate(prices, now, starts.len(), |stamp| {
            starts
                .partition_point(|&start| start <= stamp)
                .checked_sub(1)
        })?;
        result["period"] = json!(period);
        result["bucket_starts"] = json!(starts);
        Ok(result)
    }

    fn aggregate(
        &self,
        prices: &Prices,
        now: i64,
        count: usize,
        index: impl Fn(i64) -> Option<usize>,
    ) -> Result<Value, Health> {
        let mut buckets = vec![0u64; count];
        let mut parts = [0u64; 4];
        let mut total = 0u64;
        let mut trend = Trend::new(count);
        let mut by_model = std::collections::BTreeMap::new();
        for &(stamp, ref models) in self.samples.iter() {
            if stamp > now {
                continue;
            }
            let Some(bucket) = index(stamp) else { continue };
            trend.records += 1;
            for model in models {
                let (tokens, cost, logged, estimated, series) = by_model
                    .entry(&model.name)
                    .or_insert_with(|| (0u64, Some(0u128), false, false, Trend::new(count)));
                for (sum, delta) in parts.iter_mut().zip(model.parts) {
                    total = total.checked_add(delta).ok_or(Health::SchemaChanged)?;
                    *tokens += delta;
                    *sum += delta;
                    buckets[bucket] += delta;
                }
                trend.record(stamp, bucket, model);
                series.record(stamp, bucket, model);
                series.records += 1;
                let price = if let Some(ticks) = model.ticks {
                    *logged = true;
                    Some(u128::from(ticks))
                } else {
                    *estimated = true;
                    pricing::estimate(prices, &model.name, model.parts, model.hour_writes).map(
                        |(ticks, writes)| {
                            series.writes += writes;
                            ticks
                        },
                    )
                };
                if let Some(ticks) = price {
                    series.costs[bucket] += ticks;
                }
                *cost = cost.and_then(|sum| sum.checked_add(price?));
            }
        }
        let mut rows: Vec<_> = by_model.into_iter().collect();
        rows.sort_by_key(|(_, (count, ..))| std::cmp::Reverse(*count));
        let mut subtotal = None;
        let mut partial = false;
        let mut rates_only = true;
        let models: Vec<_> = rows
            .into_iter()
            .map(|(name, (tokens, cost, logged, estimated, series))| {
                let basis = if let Some(ticks) = cost {
                    *subtotal.get_or_insert(0u128) += ticks;
                    rates_only &= !logged;
                    trend.writes += series.writes;
                    for (sum, cost) in trend.costs.iter_mut().zip(&series.costs) {
                        *sum += cost;
                    }
                    if logged && estimated { "mixed" } else if logged { "log" } else { "rates" }
                } else {
                    partial = true;
                    "unpriced"
                };
                json!({"name":name,"tokens":tokens,"estimated_usd":cost.map(pricing::usd),"basis":basis,
                       "trend":series.json(cost.is_some(), !logged)})
            })
            .collect();
        Ok(json!({
            "models": models, "estimated_usd": subtotal.map(pricing::usd),
            "partial": partial, "total": total, "buckets": buckets,
            "first_observed_at": trend.first, "observed_at": trend.last,
            "trend": trend.json(subtotal.is_some(), rates_only),
            "uncached": parts[0], "cached": parts[1], "output": parts[2], "cache_write": parts[3]
        }))
    }
}

pub fn view(histories: &Histories, now: i64, prices: &Prices) -> Vec<Value> {
    let calendar = calendar_starts(now, &Local);
    AGENTS
        .iter()
        .map(|agent| {
            let history = histories.get(agent.id).unwrap_or(&Err(Health::NoData));
            let result = history.as_ref().map_err(|e| *e).and_then(|h| {
                let windows = HOURS
                    .into_iter()
                    .map(|hours| h.window(now, hours, prices))
                    .collect::<Result<Vec<_>, _>>()?;
                let mut result = json!({"fetched_at":h.fetched_at,"windows":windows,"pricing_as_of":pricing::AS_OF});
                if let Some([hours, days]) = &calendar {
                    result["calendar_windows"] = json!([
                        h.calendar_window(now, "today", hours, prices)?,
                        h.calendar_window(now, "month", days, prices)?
                    ]);
                }
                Ok(result)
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
        if let Some(object) = source.as_object_mut() {
            object.remove("calendar_windows");
            object.remove("pricing_as_of");
        }
        if let Some(windows) = source["windows"].as_array_mut().filter(|w| w.len() > 2) {
            for window in windows.iter_mut() {
                window.as_object_mut()?.remove("trend");
                for model in window.get_mut("models")?.as_array_mut()? {
                    model.as_object_mut()?.remove("trend");
                }
            }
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
