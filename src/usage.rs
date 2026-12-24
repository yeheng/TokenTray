// Codex counters are cumulative per rollout. Keep only recent increments in memory.
use crate::model::{Health, MINUTE};
use chrono::DateTime;
use serde::Deserialize;
use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Read};
use std::path::Path;
use std::time::UNIX_EPOCH;

const HOUR: i64 = 60 * MINUTE;
const BUCKETS: usize = 12;

#[derive(Deserialize, Copy, Clone, PartialEq)]
struct Counts {
    input_tokens: u64,
    cached_input_tokens: u64,
    output_tokens: u64,
    total_tokens: u64,
}

impl Counts {
    fn parts(self) -> Option<[u64; 3]> {
        if self.input_tokens.checked_add(self.output_tokens)? != self.total_tokens {
            return None;
        }
        Some([
            self.input_tokens.checked_sub(self.cached_input_tokens)?,
            self.cached_input_tokens,
            self.output_tokens,
        ])
    }
}

pub struct History {
    samples: Vec<(i64, [u64; 3])>,
    fetched_at: i64,
}

impl History {
    pub fn read(root: &Path, now: i64) -> Result<Self, Health> {
        let mut history = History {
            samples: vec![],
            fetched_at: now,
        };
        for (mtime, path) in crate::codex::rollouts(root)? {
            if mtime
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_millis() as i64
                <= now - 3 * HOUR
            {
                break;
            }
            let file = crate::codex::open(&path)?;
            let size = file.metadata().map_err(|_| Health::ReadError)?.len();
            history.scan(BufReader::new(file.take(size)))?;
        }
        Ok(history)
    }

    fn scan(&mut self, mut reader: impl BufRead) -> Result<(), Health> {
        let mut previous = None;
        let mut buffer = Vec::new();
        loop {
            buffer.clear();
            let n = reader
                .by_ref()
                .take(2 * 1024 * 1024)
                .read_until(b'\n', &mut buffer)
                .map_err(|_| Health::ReadError)?;
            if n == 0 {
                break;
            }
            if !buffer.ends_with(b"\n")
                && !reader.fill_buf().map_err(|_| Health::ReadError)?.is_empty()
            {
                reader.skip_until(b'\n').map_err(|_| Health::ReadError)?;
                continue;
            }
            if !std::str::from_utf8(&buffer).is_ok_and(|s| s.contains("\"token_count\"")) {
                continue;
            }
            let Ok(row) = serde_json::from_slice::<Value>(&buffer) else {
                continue;
            };
            let payload = &row["payload"];
            if row["type"] != "event_msg"
                || payload["type"] != "token_count"
                || payload["info"].is_null()
            {
                continue;
            }
            let info = &payload["info"];
            let stamp = row["timestamp"]
                .as_str()
                .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
                .ok_or(Health::SchemaChanged)?
                .timestamp_millis();
            let counters = serde_json::from_value::<Counts>(info["total_token_usage"].clone())
                .ok()
                .and_then(Counts::parts);
            let prior = std::mem::replace(&mut previous, counters);
            if stamp <= self.fetched_at - 3 * HOUR || stamp > self.fetched_at {
                continue;
            }
            let current = counters.ok_or(Health::SchemaChanged)?;
            if prior == Some(current) {
                continue;
            }
            let delta = match prior {
                Some(prev) if (0..3).all(|i| current[i] >= prev[i]) => {
                    std::array::from_fn(|i| current[i] - prev[i])
                }
                // A resumed session can start with historical totals.
                _ => serde_json::from_value::<Counts>(info["last_token_usage"].clone())
                    .ok()
                    .and_then(Counts::parts)
                    .ok_or(Health::SchemaChanged)?,
            };
            if delta != [0; 3] {
                self.samples.push((stamp, delta))
            }
        }
        Ok(())
    }

    fn window(&self, now: i64, hours: i64) -> Result<Value, Health> {
        let start = now - hours * HOUR;
        let interval = hours * HOUR / BUCKETS as i64;
        let mut buckets = [0u64; BUCKETS];
        let mut parts = [0u64; 3];
        let mut total = 0u64;
        let mut observed_at = None;
        for &(stamp, delta) in &self.samples {
            if stamp <= start || stamp > now {
                continue;
            }
            let bucket = ((stamp - start - 1) / interval) as usize;
            for i in 0..3 {
                total = total.checked_add(delta[i]).ok_or(Health::SchemaChanged)?;
                parts[i] += delta[i];
                buckets[bucket] += delta[i];
            }
            observed_at = observed_at.max(Some(stamp));
        }
        Ok(
            json!({"hours":hours,"total":total,"buckets":buckets,"observed_at":observed_at,
            "uncached":parts[0],"cached":parts[1],"output":parts[2]}),
        )
    }
}

pub fn view(history: &Result<History, Health>, now: i64) -> Value {
    let result = history.as_ref().map_err(|e| *e).and_then(|h| {
        Ok(json!({"source":"codex-rollout","fetched_at":h.fetched_at,
            "windows":[h.window(now,1)?,h.window(now,3)?]}))
    });
    result.unwrap_or_else(|error| json!({"source":"codex-rollout","error":error,"windows":[]}))
}

#[cfg(test)]
mod tests {
    use super::*;

    const NOW: i64 = 1_735_689_600_000;
    fn event(age: i64, counts: [u64; 3], last: [u64; 3]) -> String {
        let tokens = |[a, b, c]: [u64; 3]| {
            json!({"input_tokens":a+b, "cached_input_tokens":b,
                "output_tokens":c, "reasoning_output_tokens":c, "total_tokens":a+b+c})
        };
        let stamp = DateTime::from_timestamp_millis(NOW - age)
            .unwrap()
            .to_rfc3339();
        format!(
            "{}\n",
            json!({"timestamp":stamp,"type":"event_msg","payload":{"type":"token_count",
            "info":{"total_token_usage":tokens(counts),"last_token_usage":tokens(last)}}})
        )
    }

    #[test]
    fn rolling_windows_deduplicate_and_exclude_historical_usage() {
        let mut h = History {
            samples: vec![],
            fetched_at: NOW,
        };
        let log = event(3 * HOUR, [100, 80, 40], [100, 80, 40])
            + &event(HOUR, [200, 120, 60], [100, 40, 20])
            + &event(59 * MINUTE, [200, 120, 60], [100, 40, 20])
            + &event(55 * MINUTE, [230, 120, 70], [30, 0, 10])
            + &event(0, [4, 4, 2], [4, 4, 2])
            + &event(-1, [5, 5, 5], [1, 1, 3]);
        h.scan(log.as_bytes()).unwrap();
        h.scan(event(MINUTE, [400, 80, 20], [6, 1, 3]).as_bytes())
            .unwrap();
        let hour = h.window(NOW, 1).unwrap();
        assert_eq!(hour["total"], 60);
        assert_eq!(hour["uncached"], 40);
        assert_eq!(hour["cached"], 5);
        assert_eq!(hour["output"], 15);
        assert_eq!(
            hour["buckets"],
            json!([40, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 20])
        );
        assert_eq!(h.window(NOW, 3).unwrap()["total"], 220);
        assert_eq!(h.window(NOW + HOUR, 1).unwrap()["observed_at"], Value::Null);
    }

    #[test]
    fn chart_fixture_has_consistent_slices_and_buckets() {
        let fixture: Value =
            serde_json::from_str(include_str!("../fixtures/token-usage.json")).unwrap();
        let windows = fixture["windows"].as_array().unwrap();
        for w in windows {
            let sum = |v: &Value| v.as_u64().unwrap();
            let buckets = w["buckets"].as_array().unwrap();
            assert_eq!(buckets.len(), BUCKETS);
            assert_eq!(w["total"], buckets.iter().map(sum).sum::<u64>());
            assert_eq!(
                w["total"],
                sum(&w["uncached"]) + sum(&w["cached"]) + sum(&w["output"])
            );
        }
        for (i, group) in windows[0]["buckets"]
            .as_array()
            .unwrap()
            .chunks(3)
            .enumerate()
        {
            assert_eq!(
                windows[1]["buckets"][8 + i],
                group.iter().map(|n| n.as_u64().unwrap()).sum::<u64>()
            );
        }
    }

    #[test]
    fn scan_is_independent_of_quota_tail_and_rejects_invalid_counts() {
        let mut history = History {
            samples: vec![],
            fetched_at: NOW,
        };
        let log = event(0, [4, 4, 2], [4, 4, 2]) + &"x".repeat(3 * 1024 * 1024);
        history.scan(log.as_bytes()).unwrap();
        assert_eq!(history.window(NOW, 1).unwrap()["total"], 10);
        let bad = event(0, [4, 4, 2], [4, 4, 2])
            .replace("\"cached_input_tokens\":4", "\"cached_input_tokens\":9");
        assert_eq!(history.scan(bad.as_bytes()), Err(Health::SchemaChanged));
    }
}
