use super::*;
use chrono::DateTime;
use pricing::BUILTINS;
use std::{fs, io::Write, path::PathBuf};

fn read(home: Option<&Path>, now: i64, only: Option<&str>) -> Histories {
    super::read(home, now, only, &Histories::new())
}

fn log_file(home: &Path, name: &str, body: &str) -> PathBuf {
    let path = home.join(name);
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(&path, body).unwrap();
    path
}

fn append(path: &Path, body: &str) {
    fs::OpenOptions::new()
        .append(true)
        .open(path)
        .unwrap()
        .write_all(body.as_bytes())
        .unwrap();
}

fn temp_home() -> (tempfile::TempDir, PathBuf) {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap();
    (dir, home)
}
const CODEX: &str = ".codex/sessions/rollout-test.jsonl";
const CLAUDE: &str = ".claude/projects/private-project/chat.jsonl";
const GROK: &str = ".grok/sessions/project/session-id/updates.jsonl";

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
    let (_dir, home) = temp_home();
    let log = event(3 * HOUR, [100, 80, 40], [100, 80, 40])
        + &event(HOUR, [200, 120, 60], [100, 40, 20])
        + &event(59 * MINUTE, [200, 120, 60], [100, 40, 20])
        + &event(55 * MINUTE, [230, 120, 70], [30, 0, 10])
        + &event(0, [4, 4, 2], [4, 4, 2])
        + &event(-1, [5, 5, 5], [1, 1, 3]);
    log_file(&home, CODEX, &log);
    log_file(
        &home,
        ".codex/sessions/rollout-other.jsonl",
        &event(MINUTE, [400, 80, 20], [6, 1, 3]),
    );
    let mut results = read(Some(&home), NOW, None);
    let codex = results.remove(CODEX_ID).unwrap();
    let h = codex.unwrap();
    let hour = h.window(NOW, 1, &BUILTINS).unwrap();
    assert_eq!(hour["total"], 60);
    assert_eq!(hour["uncached"], 40);
    assert_eq!(hour["cached"], 5);
    assert_eq!(hour["output"], 15);
    assert_eq!(
        hour["buckets"],
        json!([40, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 20])
    );
    assert_eq!(h.window(NOW, 3, &BUILTINS).unwrap()["total"], 220);
    assert_eq!(
        h.window(NOW + HOUR, 1, &BUILTINS).unwrap()["observed_at"],
        Value::Null
    );
}

#[test]
fn chart_fixture_has_consistent_slices_and_buckets() {
    let fixture: Value =
        serde_json::from_str(include_str!("../../fixtures/token-usage.json")).unwrap();
    for item in std::iter::once(&fixture).chain(fixture["other_sources"].as_array().unwrap()) {
        let windows = item["windows"].as_array().unwrap();
        for w in windows
            .iter()
            .chain(item["extended_windows"].as_array().into_iter().flatten())
        {
            let sum = |v: &Value| v.as_u64().unwrap();
            let buckets = w["buckets"].as_array().unwrap();
            assert_eq!(buckets.len(), bucket_count(w["hours"].as_i64().unwrap()));
            assert_eq!(w["total"], buckets.iter().map(sum).sum::<u64>());
            assert_eq!(
                w["total"],
                sum(&w["uncached"])
                    + sum(&w["cached"])
                    + sum(&w["output"])
                    + w["cache_write"].as_u64().unwrap_or(0)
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
}

#[test]
fn scan_is_independent_of_quota_tail_and_rejects_invalid_counts() {
    let (_dir, home) = temp_home();
    let log = event(0, [4, 4, 2], [4, 4, 2]) + &"x".repeat(3 * 1024 * 1024);
    let path = log_file(&home, CODEX, &log);
    let mut results = read(Some(&home), NOW, None);
    let codex = results.remove(CODEX_ID).unwrap();
    let history = codex.unwrap();
    assert_eq!(history.window(NOW, 1, &BUILTINS).unwrap()["total"], 10);
    let bad = event(0, [4, 4, 2], [4, 4, 2])
        .replace("\"cached_input_tokens\":4", "\"cached_input_tokens\":9");
    fs::write(path, bad).unwrap();
    assert!(matches!(
        read(Some(&home), NOW, None)[CODEX_ID],
        Err(Health::SchemaChanged)
    ));
}

#[test]
fn cursor_survives_restart_partial_append_and_replacement() {
    let (_dir, home) = temp_home();
    let first = event(MINUTE, [80, 10, 10], [4, 2, 1]);
    let path = log_file(&home, CODEX, &first);
    let total = || {
        read(Some(&home), NOW, None)[CODEX_ID]
            .as_ref()
            .unwrap()
            .window(NOW, 1, &BUILTINS)
            .unwrap()["total"]
            .as_u64()
            .unwrap()
    };
    assert_eq!(total(), 7);
    let mut next: Value = serde_json::from_str(&event(0, [82, 10, 11], [0; 3])).unwrap();
    next["payload"]["info"]["last_token_usage"] = Value::Null;
    let line = next.to_string();
    append(&path, &line[..70]);
    assert_eq!(total(), 7);
    let db = store::open(&home).unwrap();
    assert_eq!(
        db.query_row("SELECT pos FROM files", [], |r| r.get::<_, usize>(0))
            .unwrap(),
        first.len()
    );
    append(&path, &format!("{}\n", &line[70..]));
    assert_eq!(total(), 10);
    assert_eq!(total(), 10);
    fs::write(&path, event(0, [3, 2, 1], [3, 2, 1])).unwrap();
    assert_eq!(total(), 6);
    assert_eq!(
        read(Some(&home), NOW + RETENTION, None)[CODEX_ID]
            .as_ref()
            .unwrap()
            .samples
            .len(),
        0
    );
    assert_eq!(
        db.query_row("SELECT COUNT(*) FROM events", [], |r| r.get::<_, usize>(0))
            .unwrap(),
        0
    );
}

#[test]
fn codex_uses_last_ignores_fork_history_and_archive_duplicates() {
    let (_dir, home) = temp_home();
    let meta=json!({"type":"session_meta","timestamp":NOW-2*MINUTE,"payload":{"id":"child","forked_from_id":"parent"}}).to_string();
    let log = meta
        + "\n"
        + &event(3 * MINUTE, [60, 5, 2], [6, 2, 1])
        + &event(MINUTE, [300, 50, 22], [2, 1, 1]);
    log_file(&home, CODEX, &log);
    log_file(&home, ".codex/archived_sessions/rollout-copy.jsonl", &log);
    let mut results = read(Some(&home), NOW, None);
    let codex = results.remove(CODEX_ID).unwrap();
    assert_eq!(
        codex.unwrap().window(NOW, 1, &BUILTINS).unwrap()["total"],
        4
    );
}

fn assistant(output: u64, done: bool) -> String {
    format!(
        "{}\n",
        json!({"type":"assistant","timestamp":NOW,"message":{"id":"private-message",
       "content":"private-content","stop_reason":done.then_some("end_turn"),"usage":{
        "input_tokens":10,"cache_read_input_tokens":30,"cache_creation_input_tokens":5,"output_tokens":output}}})
    )
}

#[test]
fn claude_replaces_partial_message_without_persisting_text_or_paths() {
    let (_dir, home) = temp_home();
    let path = log_file(&home, CLAUDE, &assistant(1, false));
    let mut results = read(Some(&home), NOW, None);
    let claude = results.remove("claude-code").unwrap();
    assert_eq!(
        claude.unwrap().window(NOW, 1, &BUILTINS).unwrap()["total"],
        46
    );
    append(&path, &(assistant(9, true) + &assistant(1, false)));
    let mut results = read(Some(&home), NOW, None);
    let claude = results.remove("claude-code").unwrap();
    let w = claude.unwrap().window(NOW, 1, &BUILTINS).unwrap();
    assert_eq!(w["total"], 54);
    assert_eq!(w["cache_write"], 5);
    assert_eq!(w["cached"], 30);
    let bytes = fs::read(home.join("Library/Caches/TokenTray/usage-v1.sqlite3")).unwrap();
    assert!(!String::from_utf8_lossy(&bytes).contains("private-"));
}

#[test]
fn claude_trend_counts_sessions_and_includes_subagents_only_once() {
    let (_dir, home) = temp_home();
    let mut row: Value = serde_json::from_str(&assistant(5, true)).unwrap();
    row["sessionId"] = json!("private-session");
    row["message"]["model"] = json!("claude-sonnet-4-6");
    let mut log = row.to_string() + "\n";
    row["message"]["id"] = json!("second");
    row["agentId"] = json!("private-agent");
    row["timestamp"] = json!(NOW - 10 * MINUTE);
    log += &(row.to_string() + "\n");
    log_file(&home, CLAUDE, &log);
    let h = read(Some(&home), NOW, Some("claude-code"));
    let w = h["claude-code"]
        .as_ref()
        .unwrap()
        .window(NOW, 1, &BUILTINS)
        .unwrap();
    let trend = &w["trend"];
    assert_eq!(w["total"], 100);
    assert_eq!(trend["records"], 2);
    assert_eq!(trend["sessions"], 1);
    assert_eq!(trend["subagent"], 50);
    assert_eq!(trend["write_usd"], "0.0000375000");
    assert_eq!(trend["parts"][9], json!([10, 30, 5, 5]));
    assert_eq!(trend["costs"][11], "0.0001327500");
    assert_eq!(trend, &w["models"][0]["trend"]);
    assert!(!w.to_string().contains("private-"));
    let bytes = fs::read(home.join("Library/Caches/TokenTray/usage-v1.sqlite3")).unwrap();
    assert!(!String::from_utf8_lossy(&bytes).contains("private-"));
}

#[test]
fn grok_keeps_equal_turns_and_does_not_add_model_totals_twice() {
    let (_dir, home) = temp_home();
    let turn = |id: &str| {
        format!(
            "{}\n",
            json!({"method":"_x.ai/session/update","timestamp":NOW,"params":{"update":{
        "sessionUpdate":"turn_completed","prompt_id":id,"usage":{"inputTokens":25,"outputTokens":5,
        "modelUsage":{"a":{"inputTokens":15,"cachedReadTokens":5,"outputTokens":2},
        "b":{"inputTokens":10,"outputTokens":3,"reasoningTokens":2}}}}}})
        )
    };
    let log = turn("a")
        + &turn("a")
        + &turn("b")
        + &turn("c").replace("turn_completed", "usage_snapshot");
    log_file(&home, GROK, &log);
    log_file(
        &home,
        ".grok/archived_sessions/project/session-id/updates.jsonl",
        &log,
    );
    log_file(
        &home,
        CLAUDE,
        &assistant(1, false).replace("\"input_tokens\":10", "\"input_tokens\":-10"),
    );
    let mut results = read(Some(&home), NOW, None);
    let claude = results.remove("claude-code").unwrap();
    let grok = results.remove("grok-build").unwrap();
    assert!(matches!(claude, Err(Health::SchemaChanged)));
    let w = grok.unwrap().window(NOW, 1, &BUILTINS).unwrap();
    assert_eq!(w["total"], 60);
    assert_eq!(w["cached"], 10);
    assert_eq!(w["output"], 10);
}

#[test]
fn old_schema_noise_cannot_block_a_recent_record() {
    let (_dir, home) = temp_home();
    let log = event(RETENTION + HOUR, [4, 4, 2], [4, 4, 2])
        .replace("cached_input_tokens", "old_cache")
        + &event(0, [12, 8, 4], [3, 1, 2]);
    log_file(&home, CODEX, &log);
    let mut results = read(Some(&home), NOW, None);
    let codex = results.remove(CODEX_ID).unwrap();
    assert_eq!(
        codex.unwrap().window(NOW, 1, &BUILTINS).unwrap()["total"],
        6
    );
}

#[test]
fn codex_archive_and_interleaved_replays_keep_the_original_time() {
    let (_dir, home) = temp_home();
    let log = event(2 * HOUR, [10, 5, 2], [6, 2, 1])
        + &event(MINUTE, [20, 8, 3], [1, 1, 1])
        + &event(0, [10, 5, 2], [6, 2, 1]);
    log_file(&home, CODEX, &log);
    let mut results = read(Some(&home), NOW, None);
    let codex = results.remove(CODEX_ID).unwrap();
    let h = codex.unwrap();
    assert_eq!(h.window(NOW, 1, &BUILTINS).unwrap()["total"], 3);
    assert_eq!(h.window(NOW, 3, &BUILTINS).unwrap()["total"], 12);
}

#[test]
fn local_scan_rejects_links_and_codex_only_does_not_import_other_sources() {
    let (_dir, home) = temp_home();
    let file = log_file(&home, CLAUDE, &assistant(3, true));
    let link = log_file(&home, ".claude/projects/other/dummy", "");
    std::os::unix::fs::symlink(file, link.with_extension("jsonl")).unwrap();
    let results = read(Some(&home), NOW, Some(CODEX_ID));
    assert!(!results.contains_key("claude-code"));
    let db = store::open(&home).unwrap();
    assert_eq!(
        db.query_row("SELECT COUNT(*) FROM files", [], |r| r.get::<_, usize>(0))
            .unwrap(),
        0
    );
    read(Some(&home), NOW, Some("claude-code"))["claude-code"]
        .as_ref()
        .unwrap();
    assert_eq!(
        db.query_row("SELECT COUNT(*) FROM files", [], |r| r.get::<_, usize>(0))
            .unwrap(),
        1
    );
}

#[test]
fn models_survive_restarts_and_unknown_prices_make_a_partial_total() {
    let (_dir, home) = temp_home();
    let context = |name: &str| {
        format!(
            "{}\n",
            json!({"type":"turn_context","payload":{"model":name}})
        )
    };
    let path = log_file(&home, CODEX, &context("gpt-6.3-astra"));
    read(Some(&home), NOW, None)[CODEX_ID].as_ref().unwrap();
    append(
        &path,
        &(event(0, [1, 2, 3], [1, 2, 3])
            + &context("private-data should not leak")
            + &event(0, [4, 5, 6], [3, 3, 3])),
    );
    let w = read(Some(&home), NOW, None)[CODEX_ID]
        .as_ref()
        .unwrap()
        .window(NOW, 1, &BUILTINS)
        .unwrap();
    assert_eq!(w["models"][0]["name"], "unknown");
    assert_eq!(w["models"][0]["basis"], "unpriced");
    assert_eq!(w["models"][1]["basis"], "rates");
    assert_eq!(w["models"][1]["tokens"], 6);
    assert_eq!(w["estimated_usd"], "0.0001288000");
    assert_eq!(w["trend"]["costs"][11], "0.0001288000");
    assert_eq!(w["trend"]["parts"][11], json!([4, 5, 6, 0]));
    assert!(w["models"][0]["trend"]["costs"].is_null());
    assert_eq!(w["models"][1]["trend"]["parts"][11], json!([1, 2, 3, 0]));
    assert_eq!(w["partial"], true);
    assert_eq!(
        pricing::estimate(&BUILTINS, "gpt-5.4", [272000, 1, 0, 0], 0),
        Some((13_600_005_000, 0))
    );
    assert_eq!(
        pricing::estimate(&BUILTINS, "claude-sonnet-5-5", [0, 0, 0, 3], 2),
        Some((105000, 105000))
    );
    assert_eq!(
        pricing::estimate(&BUILTINS, "claude-sonnet-5-5", [0, 0, 0, 3], 4),
        None
    );
}

#[test]
fn nested_codex_settings_and_grok_ticks_are_priced_once() {
    let (_dir, home) = temp_home();
    let settings = json!({"type":"event_msg","payload":{"type":"thread_settings_applied","thread_settings":{"model":"gpt-5.4"}}});
    log_file(
        &home,
        CODEX,
        &format!("{settings}\n{}", event(0, [1, 1, 1], [1, 1, 1])),
    );
    let turn = |partial| {
        json!({"method":"_x.ai/session/update","timestamp":NOW,"params":{"update":{
        "sessionUpdate":"turn_completed","prompt_id":"turn","usage":{"costUsdTicks":4000000000u64,"costIsPartial":partial,
        "modelUsage":{"grok-4":{"inputTokens":4,"outputTokens":1,"costUsdTicks":3000000000u64},
                      "grok-build":{"inputTokens":2,"outputTokens":1,"costUsdTicks":1000000000}}}}}})
    };
    let log = log_file(&home, GROK, &format!("{}\n", turn(false)));
    let mut results = read(Some(&home), NOW, None);
    let codex = results.remove(CODEX_ID).unwrap();
    let grok = results.remove("grok-build").unwrap();
    assert_eq!(
        codex.unwrap().window(NOW, 1, &BUILTINS).unwrap()["estimated_usd"],
        "0.0000177500"
    );
    let w = grok.unwrap().window(NOW, 1, &BUILTINS).unwrap();
    assert_eq!(w["estimated_usd"], "0.4000000000");
    assert_eq!(w["models"][0]["basis"], "log");
    assert_eq!(w["models"][0]["tokens"], 5);
    fs::write(log, format!("{}\n", turn(true))).unwrap();
    let mut results = read(Some(&home), NOW, None);
    let grok = results.remove("grok-build").unwrap();
    let partial = grok.unwrap().window(NOW, 1, &BUILTINS).unwrap();
    assert_eq!(partial["estimated_usd"], Value::Null);
    assert_eq!(partial["partial"], true);
}

#[test]
fn calendar_windows_include_local_midnight_and_retain_the_first_of_a_long_month() {
    // NOW is Dec 31 at 23:00 in this zone. The 1st is outside the rolling 30 days.
    let zone = chrono::FixedOffset::west_opt(3600).unwrap();
    let [hours, days] = calendar_starts(NOW, &zone).unwrap();
    assert_eq!(days.len(), 31);
    assert_eq!(days[0], NOW - 743 * HOUR);
    assert_eq!(hours.len(), 24);
    assert_eq!(hours[0], days[30]);
    let (_dir, home) = temp_home();
    let ages = [743 * HOUR + 1, 743 * HOUR, 23 * HOUR + 1, 23 * HOUR, 0];
    let rows: String = ages
        .iter()
        .enumerate()
        .map(|(i, age)| event(*age, [i as u64 + 1, 0, 0], [1, 0, 0]))
        .collect();
    log_file(&home, CODEX, &rows);
    let results = read(Some(&home), NOW, Some(CODEX_ID));
    let h = results[CODEX_ID].as_ref().unwrap();
    let month = h.calendar_window(NOW, "month", &days, &BUILTINS).unwrap();
    assert_eq!(month["total"], 4);
    assert_eq!(month["buckets"][0], 1);
    assert_eq!(month["buckets"][29], 1);
    assert_eq!(month["buckets"][30], 2);
    let today = h.calendar_window(NOW, "today", &hours, &BUILTINS).unwrap();
    assert_eq!(today["total"], 2);
    assert_eq!(today["buckets"][0], 1);
    assert_eq!(today["buckets"][23], 1);
    assert_eq!(h.window(NOW, 720, &BUILTINS).unwrap()["total"], 3);
    let [hours, days] = calendar_starts(NOW + HOUR, &zone).unwrap();
    assert_eq!(hours, [NOW + HOUR]);
    assert_eq!(days, hours);
    assert_eq!(
        h.calendar_window(NOW + HOUR, "today", &hours, &BUILTINS)
            .unwrap()["total"],
        0
    );
}

#[test]
fn logged_and_estimated_requests_for_the_same_model_are_counted_once() {
    let models = [Some(0), Some(10), None].map(|ticks| Model {
        name: "gpt-5.4".into(),
        parts: [1, 0, 0, 0],
        hour_writes: 0,
        ticks,
        session: None,
        subagent: None,
    });
    let h = History {
        samples: vec![(NOW, models.into())].into(),
        revision: None,
        fetched_at: NOW,
    };
    let w = h.calendar_window(NOW, "today", &[NOW], &BUILTINS).unwrap();
    assert_eq!(w["models"][0]["basis"], "mixed");
    assert_eq!(w["total"], 3);
    assert_eq!(w["estimated_usd"], "0.0000025010");
}

#[test]
fn longer_windows_backfill_and_expire_on_exact_boundaries() {
    let (_dir, home) = temp_home();
    let mut rows = String::new();
    for (i, age) in [720, 719, 168, 24, 7, 3, 1, 0].into_iter().enumerate() {
        rows += &event(age * HOUR, [i as u64 + 1, 0, 0], [1, 0, 0]);
    }
    log_file(&home, CODEX, &rows);
    // Simulate a v3 checkpoint at EOF with only the last three hours in SQLite.
    let history = read(Some(&home), NOW, None);
    let db = store::open(&home).unwrap();
    db.execute("DELETE FROM events WHERE at<=?1", [NOW - 3 * HOUR])
        .unwrap();
    db.execute_batch("PRAGMA user_version=3;").unwrap();
    drop(db);
    let after = read(Some(&home), NOW, None);
    let snapshot = legacy(&view(&after, NOW, &BUILTINS));
    assert_eq!(snapshot, legacy(&view(&history, NOW, &BUILTINS)));
    let windows = snapshot["windows"]
        .as_array()
        .unwrap()
        .iter()
        .chain(snapshot["extended_windows"].as_array().unwrap());
    for (i, w) in windows.enumerate() {
        assert_eq!(w["hours"], HOURS[i]);
        assert_eq!(w["total"], [1, 2, 3, 4, 5, 7][i]);
        let buckets = w["buckets"].as_array().unwrap();
        assert_eq!(buckets.len(), [12, 12, 14, 24, 7, 30][i]);
        assert_eq!(
            w["total"],
            buckets.iter().map(|b| b.as_u64().unwrap()).sum::<u64>()
        );
    }
    let month = &snapshot["extended_windows"][3];
    assert_eq!(month["first_observed_at"], NOW - 719 * HOUR);
    assert_eq!(month["buckets"][0], 1);
    assert_eq!(month["buckets"][29], 4);
    assert_eq!(snapshot["extended_windows"][1]["buckets"][23], 1);
    assert_eq!(snapshot["extended_windows"][0]["buckets"][11], 1);
}

const PI: &str = ".pi/agent/sessions/work/session.jsonl";
const MCODE: &str = ".minimax/v2/sessions/2026/12/25/session/messages.jsonl";
const ZCODE: &str = ".zcode/cli/db/db.sqlite";

fn pi_row() -> Value {
    json!({"type":"message","id":"private-id","timestamp":NOW,
        "message":{"role":"assistant","provider":"test","model":"MiniMax-M4","responseId":"private-response",
        "content":"private-message","usage":{"input":6,"cacheRead":3,"cacheWrite":2,"output":4,
        "reasoning":2,"totalTokens":15,"cost":{"total":0.00015}}}})
}

#[test]
fn pi_disjoint_counters_deduplication_and_single_source_refresh() {
    let (_dir, home) = temp_home();
    let mut row = pi_row();
    let path = log_file(&home, PI, &format!("{row}\n"));
    log_file(
        &home,
        ".pi/agent/sessions/fork/copy.jsonl",
        &format!("{row}\n"),
    );
    log_file(&home, CLAUDE, &assistant(3, true));
    let mut results = read(Some(&home), NOW, Some("pi"));
    assert_eq!(results.len(), 1);
    let w = results["pi"]
        .as_ref()
        .unwrap()
        .window(NOW, 1, &BUILTINS)
        .unwrap();
    assert_eq!(w["total"], 15);
    assert_eq!(w["models"][0]["name"], "MiniMax-M4");
    assert_eq!(w["estimated_usd"], "0.0001500000");
    assert!(!w.to_string().contains("private-"));
    row["message"]["responseId"] = Value::Null;
    row["message"]["usage"]["cost"]["total"] = json!(0);
    append(&path, &format!("{row}\n"));
    results.extend(read(Some(&home), NOW, Some("pi")));
    results.extend(read(Some(&home), NOW, Some("claude-code")));
    let w = results["pi"]
        .as_ref()
        .unwrap()
        .window(NOW, 1, &BUILTINS)
        .unwrap();
    assert_eq!(w["total"], 30);
    assert_eq!(w["estimated_usd"], Value::Null);
    assert_eq!(w["partial"], true);
    row["message"]["usage"]["totalTokens"] = json!(16);
    append(&path, &format!("{row}\n"));
    let results = read(Some(&home), NOW, None);
    assert!(matches!(results["pi"], Err(Health::SchemaChanged)));
    assert!(results["claude-code"].is_ok());
    let bytes = fs::read(home.join("Library/Caches/TokenTray/usage-v1.sqlite3")).unwrap();
    assert!(!String::from_utf8_lossy(&bytes).contains("private-"));
}

fn mcode_row(output: u64, total: u64, stop: &str) -> Value {
    json!({"message_id":"private-message-id","turn_id":"private-turn",
        "message":{"role":"assistant","provider":"minimax","model":"MiniMax-M4",
        "responseId":"private-response","content":"private-content","stopReason":stop,
        "timestamp":NOW,"usage":{"input":6,"cacheRead":3,"cacheWrite":2,"output":output,
        "totalTokens":total,"cost":{"total":0}}}})
}

#[test]
fn mcode_reads_nested_usage_deduplicates_and_skips_stale_records() {
    let (_dir, home) = temp_home();
    let row = mcode_row(4, 15, "pending");
    let path = log_file(&home, MCODE, &format!("{row}\n"));
    log_file(
        &home,
        ".minimax/v2/sessions/fork/session/messages.jsonl",
        &format!("{row}\n"),
    );
    log_file(
        &home,
        ".minimax/v2/sessions/old/session/messages.jsonl",
        &json!({"message_id":"old","message":{"role":"assistant",
            "timestamp":NOW - RETENTION - HOUR,"usage":{"input":"old-schema"}}})
        .to_string(),
    );
    let mut results = read(Some(&home), NOW, Some("mcode"));
    assert_eq!(results.len(), 1);
    let w = results["mcode"]
        .as_ref()
        .unwrap()
        .window(NOW, 1, &BUILTINS)
        .unwrap();
    assert_eq!(w["total"], 15);
    assert_eq!(w["uncached"], 6);
    assert_eq!(w["cached"], 3);
    assert_eq!(w["cache_write"], 2);
    assert_eq!(w["output"], 4);
    assert_eq!(w["models"][0]["name"], "MiniMax-M4");
    assert_eq!(w["estimated_usd"], Value::Null);
    assert_eq!(w["partial"], true);
    append(&path, &format!("{}\n", mcode_row(9, 20, "stop")));
    results = read(Some(&home), NOW, Some("mcode"));
    let w = results["mcode"]
        .as_ref()
        .unwrap()
        .window(NOW, 1, &BUILTINS)
        .unwrap();
    assert_eq!(w["total"], 20);
    assert_eq!(w["output"], 9);
    append(&path, &format!("{}\n", mcode_row(10, 22, "stop")));
    assert!(matches!(
        read(Some(&home), NOW, Some("mcode"))["mcode"],
        Err(Health::SchemaChanged)
    ));
    let bytes = fs::read(home.join("Library/Caches/TokenTray/usage-v1.sqlite3")).unwrap();
    assert!(!String::from_utf8_lossy(&bytes).contains("private-"));
}

#[test]
fn zcode_reconciles_cache_categories_without_copying_the_database() {
    let (_dir, home) = temp_home();
    let path = log_file(&home, ZCODE, "");
    let db = rusqlite::Connection::open(&path).unwrap();
    db.execute_batch(
        "CREATE TABLE model_usage(id TEXT PRIMARY KEY, completed_at INTEGER, model_id TEXT,
        input_tokens INTEGER, cache_read_input_tokens INTEGER, output_tokens INTEGER,
        cache_creation_input_tokens INTEGER, computed_total_tokens INTEGER);
        CREATE TABLE turn_usage(computed_total_tokens INTEGER);
        INSERT INTO turn_usage VALUES (32);",
    )
    .unwrap();
    for (id, at, input) in [
        ("included", NOW, 12),
        ("separate", NOW - HOUR, 7),
        ("old", NOW - RETENTION, 12),
        ("future", NOW + 1, 12),
    ] {
        db.execute(
            "INSERT INTO model_usage VALUES(?1,?2,'GLM-5.4',?3,3,4,2,16)",
            rusqlite::params![id, at, input],
        )
        .unwrap();
    }
    let before = fs::read(&path).unwrap();
    let results = read(Some(&home), NOW, Some("zcode"));
    let h = results["zcode"].as_ref().unwrap();
    assert_eq!(h.window(NOW, 1, &BUILTINS).unwrap()["total"], 16);
    let w = h.window(NOW, 720, &BUILTINS).unwrap();
    assert_eq!(w["total"], 32);
    assert_eq!(w["uncached"], 14);
    assert_eq!(w["cached"], 6);
    assert_eq!(w["cache_write"], 4);
    assert_eq!(w["models"][0]["name"], "GLM-5.4");
    assert_eq!(before, fs::read(&path).unwrap());
    assert!(!home.join("Library/Caches/TokenTray").exists());
    db.execute("UPDATE model_usage SET computed_total_tokens=1", [])
        .unwrap();
    assert!(matches!(
        read(Some(&home), NOW, Some("zcode"))["zcode"],
        Err(Health::SchemaChanged)
    ));
    drop(db);
    fs::rename(&path, path.with_extension("old")).unwrap();
    std::os::unix::fs::symlink(path.with_extension("old"), &path).unwrap();
    assert!(matches!(
        read(Some(&home), NOW, Some("zcode"))["zcode"],
        Err(Health::ReadError)
    ));
}

#[test]
fn catalog_drives_flat_windows_and_keeps_v4_compatible() {
    let (_dir, home) = temp_home();
    let results = read(Some(&home), NOW, None);
    assert_eq!(results.len(), AGENTS.len());
    let agents = view(&results, NOW, &BUILTINS);
    for (entry, agent) in agents.iter().zip(AGENTS.iter()) {
        assert_eq!(entry["calendar_windows"][0]["period"], "today");
        assert_eq!(entry["calendar_windows"][1]["period"], "month");
        assert_eq!(entry["pricing_as_of"], pricing::AS_OF);
        assert_eq!(entry["source"], agent.id);
        assert_eq!(entry["label"], agent.label);
        assert_eq!(
            entry["windows"]
                .as_array()
                .unwrap()
                .iter()
                .map(|w| w["hours"].as_i64().unwrap())
                .collect::<Vec<_>>(),
            HOURS
        );
        assert_eq!(agent_id(agent.id), Some(agent.id));
    }
    assert!(agent_id("../../unknown").is_none());
    let old = legacy(&agents);
    assert!(old.get("calendar_windows").is_none());
    assert!(!old.to_string().contains("\"trend\""));
    assert_eq!(old["windows"].as_array().unwrap().len(), 2);
    assert_eq!(old["other_sources"].as_array().unwrap().len(), 2);
}

#[test]
fn unchanged_cursors_reuse_samples_but_time_and_file_changes_invalidate_them() {
    let (_dir, home) = temp_home();
    let path = log_file(
        &home,
        CODEX,
        &(event(RETENTION - MINUTE, [1, 0, 0], [1, 0, 0]) + &event(-MINUTE, [3, 0, 0], [2, 0, 0])),
    );
    let agent = AGENTS.iter().find(|a| a.id == CODEX_ID).unwrap();
    let mut db = store::open(&home).unwrap();
    let mut sync = |now, previous: Option<&History>| {
        store::sync(&mut db, &home, agent, now, previous).unwrap()
    };
    let first = sync(NOW, None);
    let idle = sync(NOW + 1, Some(&first));
    assert!(Arc::ptr_eq(&first.samples, &idle.samples));
    assert_eq!(idle.fetched_at, NOW + 1);
    assert_eq!(idle.window(NOW + 1, 1, &BUILTINS).unwrap()["total"], 0);
    let later = sync(NOW + MINUTE, Some(&idle));
    assert_eq!(later.samples.len(), 1);
    assert_eq!(
        later.window(NOW + MINUTE, 1, &BUILTINS).unwrap()["total"],
        2
    );
    append(&path, &event(0, [6, 0, 0], [3, 0, 0]));
    let added = sync(NOW + MINUTE, Some(&later));
    assert_eq!(
        added.window(NOW + MINUTE, 1, &BUILTINS).unwrap()["total"],
        5
    );
    fs::write(&path, event(0, [7, 0, 0], [7, 0, 0])).unwrap();
    let replaced = sync(NOW + MINUTE, Some(&added));
    assert_eq!(
        replaced.window(NOW + MINUTE, 1, &BUILTINS).unwrap()["total"],
        7
    );
    fs::remove_file(path).unwrap();
    assert!(sync(NOW + MINUTE, Some(&replaced)).samples.is_empty());
}

#[test]
fn parser_upgrade_rescans_unchanged_files() {
    let (_dir, home) = temp_home();
    log_file(&home, CODEX, &event(0, [1, 1, 1], [1, 1, 1]));
    let mut db = store::open(&home).unwrap();
    let agent = AGENTS.iter().find(|a| a.id == CODEX_ID).unwrap();
    let mut next = Agent::load(agent.source).unwrap();
    next.meta.version += 1;
    let first = store::sync(&mut db, &home, agent, NOW, None).unwrap();
    db.execute("DELETE FROM events", []).unwrap();
    assert!(
        store::sync(&mut db, &home, agent, NOW, Some(&first))
            .unwrap()
            .samples
            .is_empty()
    );
    let rebuilt = store::sync(&mut db, &home, &next, NOW, Some(&first)).unwrap();
    assert_eq!(
        rebuilt.window(NOW, 1, &BUILTINS),
        first.window(NOW, 1, &BUILTINS)
    );
    assert_eq!(
        db.query_row("SELECT count(*) FROM files", [], |row| row.get::<_, i64>(0))
            .unwrap(),
        1
    );
}

#[test]
fn custom_prices_apply_per_request_without_overwriting_logged_costs() {
    let prices = pricing::configured(
        br#"{
        "gpt-5.4":{"standard":[10000,0,20000,null,null],"long":[30000,0,40000,null,null]},
        "glm-local":{"standard":[10000,0,20000,30000,40000]}
    }"#,
    )
    .unwrap();
    assert_eq!(
        pricing::estimate(&prices, "gpt-5.4", [1, 271999, 1, 0], 0),
        Some((30000, 0))
    );
    assert_eq!(
        pricing::estimate(&prices, "gpt-5.4", [1, 272000, 1, 0], 0),
        Some((70000, 0))
    );
    assert_eq!(pricing::estimate(&prices, "gpt-5.4", [1, 0, 0, 1], 0), None);
    assert_eq!(
        pricing::estimate(&prices, "glm-local", [1, 2, 3, 2], 1),
        Some((140000, 70000))
    );
    for invalid in [
        r#"{"unknown":{"standard":[1,2,3,4,5]}}"#,
        r#"{"glm-a":{"standard":[1,-1,0,0,0]}}"#,
        r#"{"glm-a":{"standard":[null,null,null,null,null]}}"#,
    ] {
        assert!(pricing::configured(invalid.as_bytes()).is_none());
    }
    let models = [Some(10), None].map(|ticks| Model {
        name: "glm-local".into(),
        parts: [1, 0, 0, 0],
        hour_writes: 0,
        ticks,
        session: None,
        subagent: None,
    });
    let h = History {
        samples: vec![(NOW, models.into())].into(),
        revision: None,
        fetched_at: NOW,
    };
    assert!(h.window(NOW, 1, &BUILTINS).unwrap()["estimated_usd"].is_null());
    let w = h.window(NOW, 1, &prices).unwrap();
    assert_eq!(w["estimated_usd"], "0.0000010010");
    assert_eq!(w["models"][0]["basis"], "mixed");
    assert_eq!(w["trend"]["costs"][11], w["estimated_usd"]);
    assert_eq!(
        h.calendar_window(NOW, "today", &[NOW], &prices).unwrap()["estimated_usd"],
        w["estimated_usd"]
    );
}
