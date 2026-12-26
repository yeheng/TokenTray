use super::*;
use model::{MINUTE, Measure};
use std::{fs, future::Future, pin::Pin};

const NOW: i64 = 1735689660000;
const LOG: &str = include_str!("../fixtures/rollout-sample.jsonl");

fn read(log: &str) -> Result<model::Observation, Health> {
    let dir = tempfile::tempdir().unwrap();
    fs::write(dir.path().join("rollout-test.jsonl"), log).unwrap();
    codex::read(&dir.path().canonicalize().unwrap(), NOW)
}

struct MockResponse<'a> {
    status: u16,
    body: &'a str,
}

impl policy::Transport for MockResponse<'_> {
    fn send<'a>(
        &'a self,
        request: &'a policy::Authorized,
    ) -> Pin<Box<dyn Future<Output = Result<policy::RawResponse, Health>> + Send + 'a>> {
        assert_eq!(request.method, "GET");
        assert!(!request.url.contains("test-only"));
        if request.host == "openrouter.ai" {
            assert_eq!(request.url, "https://openrouter.ai/api/v1/credits");
        }
        let auth = match request.host.as_str() {
            "open.bigmodel.cn" => ("Authorization", "test-only"),
            "cursor.com" => ("Cookie", "WorkosCursorSessionToken=test-only"),
            _ => ("Authorization", "Bearer test-only"),
        };
        assert!(request.headers.contains(&(auth.0.into(), auth.1.into())));
        Box::pin(async {
            Ok(policy::RawResponse {
                status: self.status,
                headers: [("retry-after".into(), "420".into())].into(),
                set_cookies: vec![],
                body: self.body.into(),
            })
        })
    }
}

fn fetch(js: &str, status: u16, body: &str) -> Result<model::Observation, Health> {
    let meta = script::load_meta(js).unwrap();
    let cookies = meta
        .cookies
        .iter()
        .map(|c| session::Cookie {
            name: c.name.clone(),
            domain: c.domain.clone(),
            value: "test-only".into(),
            ..Default::default()
        })
        .collect();
    Builder::new_current_thread()
        .build()
        .unwrap()
        .block_on(policy::fetch(
            js,
            &meta,
            || NOW,
            meta.secret().map(|_| "test-only"),
            cookies,
            &MockResponse { status, body },
        ))
        .result
}

const CREDITS: &str = include_str!("../scripts/openrouter.js");

fn example() -> [Account; 2] {
    let mut accounts = State::build().accounts;
    accounts.truncate(2);
    accounts[0].sources[0].result = read(LOG);
    accounts[1].sources[0].result = fetch(CREDITS, 200, include_str!("../fixtures/credits.json"));
    for account in &mut accounts {
        account.sources[0].fetched_at = Some(NOW)
    }
    accounts
        .try_into()
        .unwrap_or_else(|_| panic!("expected two built-in accounts"))
}

#[test]
fn golden_snapshot_and_window_order() {
    let mut accounts = example();
    let expected: Value = serde_json::from_str(include_str!("../fixtures/snapshot.json")).unwrap();
    assert_eq!(model::snapshot(&accounts, NOW), expected);
    let swapped = LOG
        .replace("primary", "first")
        .replace("secondary", "primary")
        .replace("first", "secondary");
    accounts[0].sources[0].result = read(&swapped);
    assert_eq!(model::snapshot(&accounts, NOW), expected);
}

#[test]
fn clock_advances_without_new_observations() {
    let mut accounts = example();
    let reset = NOW + 42 * MINUTE;
    accounts[0].sources[0].fetched_at = Some(reset);
    let before = model::snapshot(&accounts, reset - 1);
    assert_eq!(
        before["dashboard"]["widgets"][0]["secondary"],
        "不到 1 分钟后重置"
    );
    let after = model::snapshot(&accounts, reset);
    assert_eq!(after["dashboard"]["widgets"][0]["state"], "no_data");
    assert!(after["accounts"][0]["sources"][0]["balances"][0]["measure"].is_null());
    assert!(!after.to_string().contains("78%"));
    let wake = NOW + 3 * 60 * MINUTE;
    accounts[0].sources[0].fetched_at = Some(wake);
    assert_eq!(
        model::snapshot(&accounts, wake)["dashboard"]["widgets"][1]["state"],
        "stale"
    );
}

#[test]
fn one_bad_source_does_not_break_the_account() {
    let [mut personal, mut api] = example();
    let mut failed = api.sources.remove(0);
    failed.scope = "organization".into();
    failed.result = Err(Health::AuthRequired);
    personal.sources.push(failed);
    let view = model::snapshot(&[personal], NOW);
    assert_eq!(view["accounts"][0]["sources"][1]["health"], "auth_required");
    assert_eq!(view["dashboard"]["widgets"][0]["primary"], "已用 78%");
}

#[test]
fn invalid_windows_are_not_silently_relabelled() {
    for bad in [
        LOG.replace("10080", "300"),
        LOG.replace("300,", "180,"),
        LOG.replace("78,", "-1,"),
        LOG.replace("1735692180", "1735992180"),
        LOG.replace("2025-", "2030-"),
    ] {
        assert_eq!(read(&bad).unwrap_err(), Health::SchemaChanged);
    }
    assert_eq!(
        read(&LOG.replace("\"codex\"", "\"other\"")).unwrap_err(),
        Health::NoData
    );
    let mut accounts = example();
    accounts[0].sources[0].result = read(&LOG.replace("78,", "125,"));
    assert_eq!(
        model::snapshot(&accounts, NOW)["dashboard"]["widgets"][0]["severity"],
        "exhausted"
    );
}

#[test]
fn ignores_links_and_unrelated_files() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("other.jsonl");
    fs::write(&file, LOG).unwrap();
    std::os::unix::fs::symlink(&file, dir.path().join("rollout-link.jsonl")).unwrap();
    assert_eq!(
        codex::read(&dir.path().canonicalize().unwrap(), NOW).unwrap_err(),
        Health::NoData
    );
}

#[test]
fn credit_is_exact_and_can_be_negative() {
    let obs = fetch(
        CREDITS,
        200,
        r#"{"data":{"total_credits":0.10,"total_usage":0.31}}"#,
    )
    .unwrap();
    assert!(matches!(obs.measures[0],Measure::Credit{amount,..} if amount.to_string()=="-0.21"));
    let precise = fetch(
        CREDITS,
        200,
        r#"{"data":{"total_credits":9007199254740993.01,"total_usage":9007199254740993}}"#,
    )
    .unwrap();
    assert!(matches!(precise.measures[0],Measure::Credit{amount,..} if amount.to_string()=="0.01"));
    for bad in [
        "not JSON",
        r#"{"data":{"total_credits":1}}"#,
        r#"{"data":{"total_credits":1,"total_usage":-1}}"#,
    ] {
        assert_eq!(fetch(CREDITS, 200, bad).unwrap_err(), Health::SchemaChanged);
    }
}

#[test]
fn scripts_request_and_parse_through_quickjs() {
    let cases = [
        (
            "deepseek",
            r#"{"balance_infos":[{"currency":"CNY","total_balance":"12.30"}]}"#,
        ),
        (
            "siliconflow",
            r#"{"status":true,"data":{"totalBalance":"12.30"}}"#,
        ),
        (
            "moonshot",
            r#"{"status":true,"data":{"available_balance":12.3}}"#,
        ),
        (
            "minimax-coding-plan",
            r#"{"model_remains":[{"model_name":"general","current_interval_used_percent":"25%"}]}"#,
        ),
        (
            "glm-coding-plan",
            r#"{"code":200,"data":{"limits":[{"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":25}]}}"#,
        ),
        (
            "kimi-coding",
            r#"{"usages":{"limit_5h":{"used_ratio":0.25}}}"#,
        ),
        (
            "cursor",
            r#"{"individualUsage":{"plan":{"totalPercentUsed":25}}}"#,
        ),
    ];
    let state = State::build();
    assert_eq!(state.scripts.len(), BUILTINS.len());
    for (id, body) in cases {
        let obs = fetch(state.scripts[id].source, 200, body).unwrap();
        match &obs.measures[..] {
            [
                Measure::Credit {
                    amount, currency, ..
                },
            ] => assert_eq!(model::money(amount, currency), "¥12.30"),
            [
                Measure::Quota {
                    used, confidence, ..
                },
            ] => assert_eq!((*used, *confidence), (25.0, "reported")),
            _ => panic!("unexpected measures for {id}"),
        }
    }
}

#[test]
fn next_can_finish_or_hit_the_step_limit() {
    let body = include_str!("../fixtures/credits.json");
    let twice = format!(
        "{CREDITS}\nexport function next(rs) {{ return rs.length < 2 ? request() : null; }}"
    );
    assert!(fetch(&twice, 200, body).is_ok());
    let forever = format!("{CREDITS}\nexport const next = request;");
    assert_eq!(fetch(&forever, 200, body).unwrap_err(), Health::ScriptError);
}

#[test]
fn scripts_cannot_move_credentials_or_follow_redirects() {
    let meta = script::load_meta(CREDITS).unwrap();
    let req = script::request(CREDITS, NOW).unwrap();
    for url in [
        "https://openrouter.ai/api/v1/keys",
        "https://example.org/api/v1/credits",
        "https://openrouter.ai/api/v1/credits?key={{secrets.billing}}",
    ] {
        let mut bad = req.clone();
        bad.url = url.into();
        assert!(matches!(
            policy::authorize(&bad, &meta, Some("test-only"), &[], NOW),
            Err(Health::ScriptError)
        ));
    }
    let mut bad = req;
    bad.headers
        .insert("X-Other".into(), "{{secrets.billing}}".into());
    assert!(matches!(
        policy::authorize(&bad, &meta, Some("test-only"), &[], NOW),
        Err(Health::ScriptError)
    ));
    for (status, health) in [
        (302, Health::NetworkError),
        (401, Health::AuthRequired),
        (429, Health::RateLimited),
    ] {
        assert_eq!(fetch(CREDITS, status, "").unwrap_err(), health);
    }
}

#[test]
fn rejects_old_commands_and_unapproved_targets_before_io() {
    unsafe {
        let ptr = tm_engine_new();
        assert!(!ptr.is_null());
        let engine = &*ptr;
        assert_eq!(
            engine.command(br#"{"schema_version":2,"command":"refresh_codex"}"#, None),
            json!({"error":"version_mismatch","expected":VERSION,"received":2})
        );
        for command in [
            r#"{"schema_version":4,"command":"query_credits","path":"/api/v1/keys"}"#,
            r#"{"schema_version":4,"command":"refresh_codex"}"#,
        ] {
            assert_eq!(
                engine.command(command.as_bytes(), Some("test-only"))["error"],
                "invalid_command"
            );
        }
        assert_eq!(
            engine.command(
                br#"{"schema_version":4,"command":"refresh_source","source":"deepseek"}"#,
                None
            )["error"],
            "secret_required"
        );
        assert_eq!(
            engine.command(
                br#"{"schema_version":4,"command":"refresh_local","source":"../pi"}"#,
                None
            )["error"],
            "invalid_command"
        );
        let raw = tm_snapshot_json(engine);
        let snapshot = CStr::from_ptr(raw).to_str().unwrap();
        assert!(!snapshot.contains("test-only"));
        assert!(!snapshot.contains("\"fetching\":true"));
        tm_string_free(raw);
        let mut state = engine.state.lock().unwrap();
        state.source_mut("credits").unwrap().fetching = true;
        drop(state);
        for command in [
            r#"{"schema_version":4,"command":"query_credits"}"#,
            r#"{"schema_version":4,"command":"refresh_source","source":"credits"}"#,
        ] {
            assert_eq!(
                engine.command(command.as_bytes(), Some("test-only"))["status"],
                "busy"
            );
        }
        tm_engine_free(ptr);
    }
}

#[test]
#[ignore = "reads the local Codex usage fields, requires an active subscription window"]
fn local_window() {
    let obs = codex::read(
        &std::env::home_dir().unwrap().join(".codex/sessions"),
        now(),
    )
    .unwrap();
    assert!(
        obs.measures
            .iter()
            .any(|w| matches!(w,Measure::Quota{resets_at:Some(reset),..} if *reset>now()))
    );
}

#[test]
fn quota_scan_skips_token_only_rows_and_accepts_escaped_keys() {
    let mut log = LOG.replace("rate_limits", r"rate\u005flimits");
    log.push_str("\n{\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\"}}\n");
    assert_eq!(read(&log).unwrap().measures.len(), 2);
}

#[test]
fn older_schema_errors_do_not_hide_newer_valid_records() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    fs::write(root.join("rollout-live.jsonl"), LOG).unwrap();
    let old = LOG
        .replace("2025-01-01", "2024-12-31")
        .replace("10080", "60");
    fs::write(root.join("rollout-restored.jsonl"), old).unwrap();
    assert_eq!(
        codex::read(&root, NOW).unwrap().measures[0].observed_at(),
        NOW - MINUTE
    );
    fs::write(root.join("rollout-live.jsonl"), LOG.replace("10080", "60")).unwrap();
    assert_eq!(codex::read(&root, NOW).unwrap_err(), Health::SchemaChanged);
}

#[test]
fn session_keeps_only_declared_cookies() {
    let declared = vec![("WorkosCursorSessionToken".to_string(), "cursor.com".to_string())];
    let cookie = |name: &str, domain: &str, value: &str| session::Cookie {
        name: name.into(),
        value: value.into(),
        domain: domain.into(),
        path: "/".into(),
        ..Default::default()
    };
    let valid = session::validate(
        vec![
            cookie("__cf_bm", "cursor.com", "noise"),
            cookie("WorkosCursorSessionToken", ".cursor.com", "test-only"),
            cookie("WorkosCursorSessionToken", "evil.example", "test-only"),
        ],
        &declared,
        NOW,
    )
    .unwrap();
    assert_eq!(valid.len(), 1);
    assert_eq!(valid[0].name, "WorkosCursorSessionToken");
    assert_eq!(valid[0].domain, "cursor.com");
    assert_eq!(
        session::validate(
            vec![cookie("WorkosCursorSessionToken", "cursor.com", "bad;value")],
            &declared,
            NOW
        )
        .unwrap_err(),
        "invalid_cookie"
    );
    unsafe {
        let ptr = tm_engine_new();
        let engine = &*ptr;
        let reply = engine.session_set(
            "cursor",
            r#"[{"name":"WorkosCursorSessionToken","value":"test-only","domain":"cursor.com","path":"/"},{"name":"__cf_bm","value":"noise","domain":"cursor.com","path":"/"}]"#,
        );
        assert_eq!(reply, json!({"status":"ok","count":1}));
        let stored = engine.session_json("cursor");
        assert!(stored.contains("WorkosCursorSessionToken"));
        assert!(!stored.contains("noise"));
        let unrelated = r#"[{"name":"other","domain":"cursor.com","value":"noise"}]"#;
        assert_eq!(engine.session_set("cursor", unrelated)["count"], 0);
        assert_eq!(engine.session_json("cursor"), stored);
        assert_eq!(
            engine.session_set("deepseek", "[]"),
            json!({"error":"no_session_auth"})
        );
        assert_eq!(
            engine.session_set("missing", "[]"),
            json!({"error":"invalid_source"})
        );
        let raw = tm_snapshot_json(engine);
        let snapshot = CStr::from_ptr(raw).to_str().unwrap();
        assert!(!snapshot.contains("test-only"));
        tm_string_free(raw);
        tm_engine_free(ptr);
    }
}

#[test]
fn rate_limit_deadline_and_reset_are_source_local() {
    let meta = script::load_meta(CREDITS).unwrap();
    let runtime = Builder::new_current_thread().build().unwrap();
    for (status, expected) in [(429, Some(NOW + 420_000)), (401, None)] {
        let outcome = runtime.block_on(policy::fetch(
            CREDITS,
            &meta,
            || NOW,
            Some("test-only"),
            vec![],
            &MockResponse { status, body: "" },
        ));
        assert_eq!(outcome.retry_at, expected);
    }
    let engine = Engine {
        runtime,
        state: Arc::new(Mutex::new(State::build())),
        notify: None,
    };
    let cookie =
        r#"[{"name":"WorkosCursorSessionToken","value":"test-only","domain":"cursor.com"}]"#;
    assert_eq!(engine.session_set("cursor", cookie)["count"], 1);
    // The current-thread runtime cannot poll the task before we remove it.
    assert_eq!(
        engine.refresh_source("cursor".into(), None)["status"],
        "started"
    );
    let reset = br#"{"schema_version":4,"command":"reset_source","source":"cursor"}"#;
    assert_eq!(engine.command(reset, None)["status"], "ok");
    assert_eq!(engine.session_json("cursor"), "[]");
    let mut state = engine.state.lock().unwrap();
    assert!(state.requests.is_empty());
    let cursor = state.source_mut("cursor").unwrap();
    assert!(!cursor.fetching && cursor.fetched_at.is_none());
    assert_eq!(cursor.result.as_ref().unwrap_err(), &Health::AuthRequired);
    assert_eq!(cursor.cadence_ms, Some(300_000));
    assert_eq!(
        state.source_mut("kimi-coding").unwrap().cadence_ms,
        Some(90_000)
    );
}

#[test]
fn quota_distinguishes_missing_values_from_zero() {
    let state = State::build();
    let cursor = state.scripts["cursor"].source;
    let kimi = state.scripts["kimi-coding"].source;
    let used = |js, body: &str| {
        fetch(js, 200, body)
            .ok()
            .and_then(|obs| match obs.measures[0] {
                Measure::Quota {
                    used, confidence, ..
                } => Some((used, confidence)),
                _ => None,
            })
    };
    assert_eq!(
        used(
            cursor,
            r#"{"individualUsage":{"plan":{"totalPercentUsed":null,"used":80,"limit":100}}}"#
        ),
        Some((80., "derived"))
    );
    assert_eq!(
        used(
            kimi,
            r#"{"limits":[{"window":{"duration":300,"timeUnit":"TIME_UNIT_MINUTE"},"detail":{"remaining":10,"limit":100}}]}"#
        ),
        Some((90., "derived"))
    );
    for value in ["null", "false", r#""""#, r#"" ""#, "[]"] {
        assert_eq!(
            used(
                cursor,
                &format!(r#"{{"individualUsage":{{"plan":{{"totalPercentUsed":{value}}}}}}}"#)
            ),
            None
        );
        assert_eq!(
            used(
                kimi,
                &format!(r#"{{"usages":{{"limit_5h":{{"used_ratio":{value}}}}}}}"#)
            ),
            None
        );
    }
    assert_eq!(
        used(
            kimi,
            r#"{"limits":[{"window":{"duration":300,"timeUnit":"TIME_UNIT_MINUTE"},"detail":{"used":"","limit":100}}]}"#
        ),
        None
    );
    assert_eq!(
        used(
            cursor,
            r#"{"individualUsage":{"plan":{"totalPercentUsed":0}}}"#
        ),
        Some((0., "reported"))
    );
    assert_eq!(
        used(kimi, r#"{"usages":{"limit_5h":{"used_ratio":"0"}}}"#),
        Some((0., "reported"))
    );
}

#[test]
fn cookie_expiration_removes_the_saved_value() {
    let declared = vec![("session".into(), "cursor.com".into())];
    for deletion in [
        "session=; Max-Age=0",
        "session=; Expires=Thu, 01 Jan 1970 00:00:00 GMT",
    ] {
        let mut jar = vec![];
        let mut apply =
            |header| session::apply_set_cookie(&mut jar, header, "cursor.com", &declared, NOW);
        assert!(apply("session=old"));
        assert!(!apply("session="));
        assert!(apply(deletion));
        assert!(jar.is_empty());
    }
}
