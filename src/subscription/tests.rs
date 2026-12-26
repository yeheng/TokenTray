use super::*;

#[test]
fn windows_require_an_identity_and_keep_overages() {
    let data = json!({"rateLimitsByLimitId":{"codex":{"primary":{"windowDurationMins":300,"usedPercent":102,"resetsAt":1800000000}}},"rateLimits":{"limitId":"other"}});
    let w = codex(&data).unwrap();
    assert_eq!(w[0].used, 102.);
    assert_eq!(w[0].title, "5 小时窗口");
    assert_eq!(w[0].id, "5h");
    let swapped = codex(&json!({"rateLimits":{
        "primary":{"windowDurationMins":10080,"usedPercent":60},
        "secondary":{"windowDurationMins":300,"usedPercent":102}
    }}))
    .unwrap();
    assert_eq!(swapped[0].id, "week");
    assert_eq!(swapped[1].id, w[0].id);
    let same = json!({"windowDurationMins":300,"usedPercent":10});
    assert!(codex(&json!({"rateLimits":{"primary":same,"secondary":same}})).is_err());
    assert!(codex(&json!({"rateLimits":{"limitId":"other"}})).is_err());
    assert!(codex(&json!({"rateLimits":{"primary":{"usedPercent":0}}})).is_err());
    let mut doc = json!({"oauthAccount":{"accountUuid":"work"},"cachedUsageUtilization":{
        "accountUuid":"personal","fetchedAtMs":1_000_000,
        "utilization":{"five_hour":{"utilization":10.5,"resets_at":"2027-01-01T00:00:00Z"},"seven_day":{"utilization":0}}}});
    assert!(claude(&doc, 1_000_000).is_err());
    doc["cachedUsageUtilization"]["accountUuid"] = json!("work");
    assert!(claude(&doc, 1_300_001).is_err());
    let (w, observed) = claude(&doc, 1_100_000).unwrap();
    assert_eq!(observed, 1_000_000);
    assert_eq!(w.len(), 2);
    assert_eq!(w[0].reset, Some(1798761600));
    assert_eq!(w[1].used, 0.);
    assert_eq!(w[1].id, "seven_day");
    let g = grok(&json!({"config":{"monthlyLimit":{"val":1000},"used":{"val":375}}})).unwrap();
    assert_eq!(g[0].used, 37.5);
    assert!(g[0].derived);
    assert_eq!(g[0].id, "period");
    assert!(grok(&json!({"config":{"creditUsagePercent":-2}})).is_err());
}

fn mock(script: &str) -> (tempfile::TempDir, Profile) {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let exe = home.join("cli");
    fs::write(&exe, format!("#!/bin/sh\nset -eu\n{script}\n")).unwrap();
    fs::set_permissions(&exe, fs::Permissions::from_mode(0o700)).unwrap();
    (
        dir,
        Profile {
            exe,
            config: home.join(".codex"),
            home,
            variable: Some("CODEX_HOME"),
        },
    )
}

#[test]
fn cli_rpc_reads_only_expected_responses_and_kills_stalled_children() {
    let (_dir, p) = mock(
        r#"
        test "$HOME/.codex" = "$CODEX_HOME"
        read -r init
        echo '{"method":"noise","params":"private"}'
        echo '{"id":1,"result":{}}'
        read -r ready
        read -r account
        echo '{"id":2,"result":{"account":{"type":"chatgpt","email":"private"}}}'
        read -r limits
        echo '{"id":3,"result":{"rateLimits":{"secondary":{"usedPercent":7,"windowDurationMins":10080}}}}'
        read -r stall
    "#,
    );
    let data = p.run(&[], Some(&Provider::Codex), 2).unwrap();
    assert!(!data.to_string().contains("private"));
    assert_eq!(codex(&data).unwrap()[0].used, 7.);
    let (_dir, p) = mock(
        r#"
        read -r init
        echo '{"id":1,"result":{}}'
        read -r billing
        case "$billing" in *"_x.ai/billing"*) echo '{"id":2,"result":{"config":{"creditUsagePercent":15}}}';; esac
    "#,
    );
    assert_eq!(
        grok(&p.run(&[], Some(&Provider::Grok), 2).unwrap()).unwrap()[0].used,
        15.
    );
    let (_dir, p) = mock("exec /bin/sleep 5");
    assert_eq!(p.run(&[], None, 0), Err("timeout"));
    let (_dir, p) = mock(r#"read -r init; echo '{"id":1,"error":{"message":"private 401"}}'"#);
    assert_eq!(
        p.run(&[], Some(&Provider::Codex), 2),
        Err("session_expired")
    );
}

#[test]
fn profile_scope_and_command_allowlist() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let mut req = Request {
        id: "../foo".into(),
        provider: Provider::Codex,
        action: Action::Refresh,
    };
    assert_eq!(req.run(&root), Err("invalid_command"));
    let bin = root.join(".local/bin");
    fs::create_dir_all(&bin).unwrap();
    fs::write(bin.join("codex"), "").unwrap();
    req.id = "0".repeat(32);
    let a = req.profile(&root).unwrap();
    req.id = "1".repeat(32);
    let b = req.profile(&root).unwrap();
    assert_ne!(a.config, b.config);
    assert!(a.config.starts_with(&root) && b.config.starts_with(&root));
    fs::set_permissions(&b.home, fs::Permissions::from_mode(0o755)).unwrap();
    assert!(req.profile(&root).is_err());
    assert_eq!(
        handle(br#"{"id":"x","action":"exec","provider":"codex"}"#)["status"],
        "invalid_command"
    );
}

#[test]
fn claude_lifecycle_uses_only_the_selected_config() {
    let (_dir, mut profile) = mock(
        r#"
        test "$HOME/.claude" = "$CLAUDE_CONFIG_DIR"
        test -n "$USER"
        case "$*" in
          "auth login --claudeai") touch "$HOME/active";;
          "auth status --json")
            if test -f "$HOME/active"; then echo '{"loggedIn":true,"authMethod":"claude.ai"}'; else echo '{"loggedIn":false}'; exit 1; fi;;
          "-p /usage --output-format json --tools  --strict-mcp-config --setting-sources  --no-session-persistence")
            echo '{"oauthAccount":{"accountUuid":"private"},"cachedUsageUtilization":{"accountUuid":"private","fetchedAtMs":'$(date +%s)'000,"utilization":{"seven_day":{"utilization":42}}}}' > "$CLAUDE_CONFIG_DIR/.claude.json";;
          "auth logout") rm "$HOME/active";;
          *) exit 2;;
        esac
    "#,
    );
    profile.config = profile.home.join(".claude");
    profile.variable = Some("CLAUDE_CONFIG_DIR");
    private_dir(&profile.config).unwrap();
    let mut req = Request {
        id: "0".repeat(32),
        provider: Provider::Claude,
        action: Action::Login,
    };
    assert_eq!(req.execute(&profile).unwrap()["status"], "connected");
    req.action = Action::Refresh;
    let response = req.execute(&profile).unwrap();
    assert_eq!(response["windows"][0]["used"], 42.0);
    assert!(response["observed_at"].as_i64().unwrap() <= response["fetched_at"].as_i64().unwrap());
    assert!(!response.to_string().contains("private"));
    req.action = Action::Logout;
    assert_eq!(req.execute(&profile).unwrap()["status"], "disconnected");
    req.action = Action::Refresh;
    assert_eq!(req.execute(&profile), Err(AUTH));
    profile.variable = None;
    for action in [Action::Login, Action::Logout] {
        req.action = action;
        assert_eq!(req.execute(&profile), Err("invalid_command"));
    }
}

fn live_oauth(provider: Provider, tool: &str) {
    let home = std::env::home_dir().unwrap();
    let profile = Profile {
        exe: executable(&home, tool).unwrap(),
        config: home.join(format!(".{tool}")),
        home,
        variable: None,
    };
    let request = Request {
        id: String::new(),
        provider,
        action: Action::Refresh,
    };
    let response = request.execute(&profile).unwrap();
    assert_eq!(response["status"], "ok");
    let windows = response["windows"].as_array().unwrap();
    assert!(!windows.is_empty());
    assert!(windows.iter().all(|w| w["used"].is_number()));
}

#[test]
#[ignore = "queries the current Codex CLI subscription online"]
fn live_codex_oauth() {
    live_oauth(Provider::Codex, "codex");
}

#[test]
#[ignore = "queries the current Claude Code CLI subscription online"]
fn live_claude_oauth() {
    live_oauth(Provider::Claude, "claude");
}
