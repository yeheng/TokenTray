use super::*;
use model::{MINUTE, Measure};
use std::fs;

const NOW: i64 = 1735689660000;
const LOG: &str = include_str!("../fixtures/rollout-sample.jsonl");

fn read(log: &str) -> Result<model::Observation, Health> {
    let dir = tempfile::tempdir().unwrap();
    fs::write(dir.path().join("rollout-test.jsonl"), log).unwrap();
    codex::read(&dir.path().canonicalize().unwrap(), NOW)
}

fn example() -> [Account; 2] {
    let mut accounts = model::defaults();
    accounts[0].sources[0].result = read(LOG);
    accounts[1].sources[0].result =
        openrouter::parse(include_bytes!("../fixtures/credits.json"), NOW);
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
    let obs = openrouter::parse(
        br#"{"data":{"total_credits":0.10,"total_usage":0.31}}"#,
        NOW,
    )
    .unwrap();
    assert!(matches!(obs.measures[0],Measure::Credit{amount,..} if amount.to_string()=="-0.21"));
    for bad in [
        r#"{"data":{"total_credits":1}}"#,
        r#"{"data":{"total_credits":1,"total_usage":-1}}"#,
    ] {
        assert_eq!(
            openrouter::parse(bad.as_bytes(), NOW).unwrap_err(),
            Health::SchemaChanged
        );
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
        let raw = tm_snapshot_json(engine);
        let snapshot = CStr::from_ptr(raw).to_str().unwrap();
        assert!(!snapshot.contains("test-only"));
        assert!(!snapshot.contains("\"fetching\":true"));
        tm_string_free(raw);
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
