use super::*;

fn caller<'a>(session_id: &'a str, badge: &'a str) -> Caller<'a> {
    Caller { session_id, badge }
}

#[test]
fn badges_are_stable_unique_and_fit_the_driver_cap() {
    let mut sessions = Sessions::default();
    let a = sessions.label_for(&caller("a", "Codex · fix login"));
    assert_eq!(a, "Codex · fix login");
    assert_eq!(sessions.label_for(&caller("a", "renamed later")), a);
    let b = sessions.label_for(&caller("b", "Codex · fix login"));
    assert_eq!(b, "Codex · fix login 2");

    let long = sessions.label_for(&caller("c", "Claude · a very long tab title that goes on"));
    assert_eq!(long.chars().count(), MAX_LABEL_CHARS - NAME_TAG_LEN);
    assert!(long.ends_with('…'));
    let long_twin = sessions.label_for(&caller("d", "Claude · a very long tab title that goes on"));
    assert!(
        long_twin.chars().count() <= MAX_LABEL_CHARS - NAME_TAG_LEN,
        "{long_twin}"
    );
    assert!(long_twin.ends_with(" 2"), "{long_twin}");

    assert_eq!(sessions.label_for(&caller("e", "  ")), "Diri agent");
}

#[test]
fn an_app_belongs_to_one_session_until_it_goes_quiet_or_away() {
    let mut sessions = Sessions::default();
    let now = Instant::now();
    let live = |_: &str| true;
    sessions.lease("a", "A", &[10], now, &live).unwrap();
    // The holder renews freely; others are told who holds it.
    sessions
        .lease("a", "A", &[10], now + Duration::from_secs(5), &live)
        .unwrap();
    let busy = sessions
        .lease("b", "B", &[10, 11], now + Duration::from_secs(6), &live)
        .unwrap_err();
    assert_eq!(busy.code, APP_BUSY);
    assert!(busy.message.contains("\"A\""), "{}", busy.message);
    assert!(busy.message.contains("creates_new_application_instance"));
    // A refused call takes nothing, not even the free pid it also named.
    assert!(!sessions.leases.contains_key(&11));

    // Renewal restarts the holder's clock and never touches someone else's.
    let later = now + Duration::from_secs(5) + LEASE_IDLE - Duration::from_secs(1);
    sessions.renew("a", &[10], later);
    sessions.renew("b", &[10], later + Duration::from_secs(100));
    assert!(
        sessions
            .lease(
                "b",
                "B",
                &[10],
                later + LEASE_IDLE - Duration::from_secs(1),
                &live
            )
            .is_err()
    );

    // A quiet holder loses it.
    sessions
        .lease("b", "B", &[10], later + LEASE_IDLE, &live)
        .unwrap();
    assert_eq!(sessions.leases[&10].session_id, "b");

    // An ended holder loses it at once.
    sessions.lease("c", "C", &[20], now, &live).unwrap();
    sessions
        .lease("d", "D", &[20], now, &|id: &str| id != "c")
        .unwrap();

    sessions.forget_session("d");
    assert!(!sessions.leases.contains_key(&20));
    assert!(!sessions.labels.contains_key("d"));
}

#[test]
fn tags_are_invisible_and_fit_the_badge() {
    let mut sessions = Sessions::default();
    let label = sessions.label_for(&caller("a", "Claude · a very long tab title that goes on"));
    let name = tagged(&label, 0b1110_0100);
    assert_eq!(name.chars().count(), MAX_LABEL_CHARS);
    assert_eq!(visible(&name), label);
    // Every attempt at a name is a new one, wherever the count starts.
    for seed in [0, 1, 254, 255, u64::MAX] {
        let attempts: std::collections::HashSet<String> = (0..NAME_ATTEMPTS)
            .map(|attempt| tagged(&label, seed.wrapping_add(attempt)))
            .collect();
        assert_eq!(attempts.len() as u64, NAME_ATTEMPTS, "seed {seed}");
    }
}

#[test]
fn every_nested_pid_is_leased() {
    let args = json!({"steps":[{"tool":"click","args":{"pid":1,"x":3}},
                                {"tool":"type_text","args":{"pid":2,"window_id":9}},
                                {"tool":"click","args":{"pid":1}}]});
    assert_eq!(mentioned_pids(&args), vec![1, 2]);
    assert!(mentioned_pids(&json!({"pid":"not a number"})).is_empty());
}

#[test]
fn screenshots_default_to_model_size_and_stay_bounded() {
    let mut args = Map::new();
    bound_screenshot("get_window_state", &mut args);
    assert_eq!(args["max_image_dimension"], DEFAULT_IMAGE_DIMENSION);
    args.insert("max_image_dimension".into(), json!(0));
    bound_screenshot("get_window_state", &mut args);
    assert_eq!(args["max_image_dimension"], MAX_IMAGE_DIMENSION);
    let mut click = Map::new();
    bound_screenshot("click", &mut click);
    assert!(click.is_empty());
}

#[test]
fn oversized_results_lose_images_not_text() {
    let big = "A".repeat(MAX_RESULT_BYTES);
    let result = json!({"content":[{"type":"text","text":"tree"},
                                   {"type":"image","data":big,"mimeType":"image/png"}]});
    let fitted = fit_result(result).unwrap();
    let content = fitted["mcpToolResult"]["content"].as_array().unwrap();
    assert_eq!(content[0]["text"], "tree");
    assert!(content.iter().all(|block| block["type"] != "image"));
    assert!(
        content.last().unwrap()["text"]
            .as_str()
            .unwrap()
            .contains("max_image_dimension")
    );

    let text_only = json!({"content":[{"type":"text","text":"A".repeat(MAX_RESULT_BYTES)}]});
    assert_eq!(fit_result(text_only).unwrap_err().code, DRIVER_ERROR);
}

#[test]
fn summaries_end_at_the_first_sentence() {
    assert_eq!(
        first_sentence("Click a target pid. More words."),
        "Click a target pid"
    );
    assert_eq!(
        first_sentence("Press a key combination — e.g. cmd+c"),
        "Press a key combination — e.g"
    );
    assert_eq!(first_sentence("One line\nnext"), "One line");
}

/// A stand-in for `cua-driver mcp`: answers the handshake and a three-tool
/// catalog, and echoes each call's request line back as structured content.
const FAKE_DRIVER: &str = r#"#!/bin/sh
case "$1" in
  --version) printf 'cua-driver %s\n' "$(cat "$0.version" 2>/dev/null || echo 0.53.1)"; exit 0 ;;
  call)
    [ "$2" = check_permissions ] || exit 2
    cat "$0.grants" 2>/dev/null || printf '{"accessibility":true,"screen_recording":true}\n'
    exit 0 ;;
  mcp) ;;
  *) exit 2 ;;
esac
while IFS= read -r line; do
  printf '%s\n' "$line" >> "$0.log"
  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
  [ -z "$id" ] && continue
  if [ -e "$0.ungranted" ]; then
    case "$line" in
      *'"name":"click"'*)
        printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"permissions_pending: macOS Accessibility or Screen Recording permission is still pending"}],"isError":true}}\n' "$id"
        continue ;;
    esac
  fi
  case "$line" in
    *'"method":"initialize"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-06-18","capabilities":{"tools":{}}}}\n' "$id" ;;
    *'"method":"tools/list"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"launch_app","description":"Launch a macOS app in the background. More.","inputSchema":{"type":"object","properties":{"session":{"type":"string"},"bundle_id":{"type":"string"}}}},{"name":"click","description":"Click a target pid.","inputSchema":{"type":"object"}},{"name":"get_window_state","description":"Snapshot a window.","inputSchema":{"type":"object"}},{"name":"type_text","description":"Type text.","inputSchema":{"type":"object"}},{"name":"set_config","description":"Driver-wide.","inputSchema":{"type":"object"}}]}}\n' "$id" ;;
    *'"name":"start_session"'*)
      # The first name asked for belongs to an earlier pipe.
      if [ ! -e "$0.taken" ]; then
        : > "$0.taken"
        printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"session is not available to this transport"}],"isError":true,"structuredContent":{"code":"session_unavailable"}}}\n' "$id"
      else
        printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"active"}],"structuredContent":{"active":true}}}\n' "$id"
      fi ;;
    *'"name":"end_session"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"ended"}]}}\n' "$id" ;;
    *'"name":"launch_app"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"launched"}],"structuredContent":{"pid":4242,"echo":%s}}}\n' "$id" "$line" ;;
    *'"name":"type_text"'*)
      # `$0.end_next` ends the caller's session; the driver then refuses that name.
      name=$(printf '%s' "$line" | sed -n 's/.*"session":"\([^"]*\)".*/\1/p')
      if [ -e "$0.end_next" ]; then rm "$0.end_next"; printf '%s' "$name" > "$0.ended"; fi
      if [ -e "$0.ended" ] && [ "$name" = "$(cat "$0.ended")" ]; then
        printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"session has ended; tool call was rejected. Call start_session to start it again, or use a new session label."}],"isError":true,"structuredContent":{"code":"session_ended"}}}\n' "$id"
      else
        printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"ok"}],"structuredContent":{"echo":%s}}}\n' "$id" "$line"
      fi ;;
    # Either key order: serde_json keeps insertion order when another crate
    # in the build enables `preserve_order`.
    *'"x":-1'*'"name":"click"'* | *'"name":"click"'*'"x":-1'*)
      printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32000,"message":"no such point"}}\n' "$id" ;;
    *)
      printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"ok"}],"structuredContent":{"echo":%s}}}\n' "$id" "$line" ;;
  esac
done
"#;

fn fake_driver(dir: &Path) -> PathBuf {
    use std::os::unix::fs::PermissionsExt as _;
    let path = dir.join("cua-driver");
    std::fs::write(&path, FAKE_DRIVER).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    path
}

#[test]
fn agents_share_one_driver_with_their_own_badges_and_apps() {
    let temp = tempfile::tempdir().unwrap();
    let computer = ComputerUse::with_binary(Some(fake_driver(temp.path())));
    let live = |_: &str| true;
    let codex = caller("s-codex", "Codex · checkout flow");
    let claude = caller("s-claude", "Claude · settings page");

    let catalog = computer.act(&codex, "tools", json!({}), &live).unwrap();
    let names: Vec<&str> = catalog["tools"]
        .as_array()
        .unwrap()
        .iter()
        .map(|tool| tool["name"].as_str().unwrap())
        .collect();
    assert_eq!(
        names,
        ["launch_app", "click", "get_window_state", "type_text"]
    );
    assert_eq!(
        catalog["tools"][0]["summary"],
        "Launch a macOS app in the background"
    );
    let one = computer
        .act(&codex, "tools", json!({"name":"launch_app"}), &live)
        .unwrap();
    assert!(one["args"]["properties"].get("session").is_none());
    assert!(one["args"]["properties"].get("bundle_id").is_some());

    // The badge travels on every call, whatever the Agent passed.
    let launched = computer
        .act(
            &codex,
            "launch_app",
            json!({"bundle_id":"com.apple.TextEdit","session":"spoofed"}),
            &live,
        )
        .unwrap();
    let echo = &launched["mcpToolResult"]["structuredContent"]["echo"];
    let codex_name = echo["params"]["arguments"]["session"].as_str().unwrap();
    assert_eq!(visible(codex_name), "Codex · checkout flow");

    // The launcher owns the new pid; the other Agent may look but not act.
    let busy = computer
        .act(&claude, "click", json!({"pid":4242,"x":1,"y":2}), &live)
        .unwrap_err();
    assert_eq!(busy.code, APP_BUSY);
    let looked = computer
        .act(
            &claude,
            "get_window_state",
            json!({"pid":4242,"window_id":1}),
            &live,
        )
        .unwrap();
    let echo = &looked["mcpToolResult"]["structuredContent"]["echo"];
    assert_eq!(
        visible(echo["params"]["arguments"]["session"].as_str().unwrap()),
        "Claude · settings page"
    );
    assert_eq!(
        echo["params"]["arguments"]["max_image_dimension"],
        DEFAULT_IMAGE_DIMENSION
    );
    computer
        .act(&codex, "click", json!({"pid":4242,"x":1,"y":2}), &live)
        .unwrap();

    // Each badge's driver session starts once, with Diri's quick cursor,
    // under a name no earlier pipe holds: a taken name is retried with
    // another invisible tag.
    let log = std::fs::read_to_string(temp.path().join("cua-driver.log")).unwrap();
    let starts: Vec<Value> = log
        .lines()
        .map(|line| serde_json::from_str::<Value>(line).unwrap())
        .filter(|message| message["params"]["name"] == "start_session")
        .collect();
    assert_eq!(starts.len(), 3, "{starts:?}");
    let first = starts[0]["params"]["arguments"]["session"]
        .as_str()
        .unwrap();
    let second = starts[1]["params"]["arguments"]["session"]
        .as_str()
        .unwrap();
    assert_ne!(first, second);
    assert_eq!(visible(first), visible(second));
    assert_eq!(
        second, codex_name,
        "the call runs under the name that started"
    );
    assert_eq!(
        starts[0]["params"]["arguments"]["cursor_motion"]["glide_duration_ms"],
        CURSOR_GLIDE_MS
    );

    // Driver-wide tools stay with the person; unknown tools say so.
    assert_eq!(
        computer
            .act(&codex, "set_config", json!({}), &live)
            .unwrap_err()
            .code,
        UNKNOWN_TOOL
    );
    assert_eq!(
        computer
            .act(&codex, "rm_rf", json!({}), &live)
            .unwrap_err()
            .code,
        UNKNOWN_TOOL
    );
    // Long batches are split so other Agents' actions interleave.
    let steps: Vec<Value> = (0..=MAX_BATCH_STEPS)
        .map(|_| json!({"click": {"pid": 4242}}))
        .collect();
    assert_eq!(
        computer
            .act(&codex, "run_steps", json!({"steps": steps}), &live)
            .unwrap_err()
            .code,
        BATCH_TOO_LONG
    );
    // Anything that would take the person's focus is refused before the
    // driver sees it, nested batches and scripts included. The foreground
    // rung is off until the person allows it.
    for (tool, args) in [
        (
            "click",
            json!({"pid": 4242, "window_id": 1, "x": 5, "y": 5, "delivery_mode": "foreground"}),
        ),
        ("type_text", json!({"text": "hi", "scope": "desktop"})),
        ("bring_to_front", json!({"pid": 4242, "window_id": 1})),
        (
            "run_steps",
            json!({"steps": [{"bring_to_front": {"pid": 4242}}]}),
        ),
    ] {
        let refused = computer.act(&codex, tool, args.clone(), &live).unwrap_err();
        assert_eq!(
            refused.code, FOREGROUND_DENIED,
            "{tool} {args}: {refused:?}"
        );
    }
    assert_eq!(
        computer
            .act(
                &codex,
                "run_script",
                json!({"script": "cua.click({})"}),
                &live
            )
            .unwrap_err()
            .code,
        UNKNOWN_TOOL
    );
    // A driver error reaches the Agent as a driver error.
    let failed = computer
        .act(&codex, "click", json!({"pid":4242,"x":-1}), &live)
        .unwrap_err();
    assert_eq!(failed.code, DRIVER_ERROR, "{failed:?}");
    assert!(failed.message.contains("no such point"));
}

#[test]
fn concurrent_agents_are_answered_by_one_pipe() {
    let temp = tempfile::tempdir().unwrap();
    let computer = ComputerUse::with_binary(Some(fake_driver(temp.path())));
    let handles: Vec<_> = (0..10)
        .map(|n| {
            let computer = computer.clone();
            std::thread::spawn(move || {
                let id = format!("s{n}");
                let badge = format!("Agent {n}");
                computer
                    .act(
                        &caller(&id, &badge),
                        "get_window_state",
                        json!({"pid": 100 + n, "window_id": n}),
                        &|_: &str| true,
                    )
                    .map(|result| {
                        visible(
                            result["mcpToolResult"]["structuredContent"]["echo"]["params"]
                                ["arguments"]["session"]
                                .as_str()
                                .unwrap(),
                        )
                    })
            })
        })
        .collect();
    for (n, handle) in handles.into_iter().enumerate() {
        assert_eq!(handle.join().unwrap().unwrap(), format!("Agent {n}"));
    }
    let children = computer.lock().incarnation;
    assert_eq!(children, 1, "ten Agents, one driver process");
}

#[test]
fn a_driver_that_dies_is_relaunched_on_the_next_call() {
    let temp = tempfile::tempdir().unwrap();
    let computer = ComputerUse::with_binary(Some(fake_driver(temp.path())));
    let live = |_: &str| true;
    let agent = caller("s", "Agent");
    let name_on = |result: Value| {
        result["mcpToolResult"]["structuredContent"]["echo"]["params"]["arguments"]["session"]
            .as_str()
            .unwrap()
            .to_owned()
    };
    let read = json!({"pid":1,"window_id":1});
    let before = name_on(
        computer
            .act(&agent, "get_window_state", read.clone(), &live)
            .unwrap(),
    );
    {
        let mut inner = computer.lock();
        let child = inner.child.as_mut().unwrap();
        child.kill().unwrap();
        child.wait().unwrap();
    }
    let after = name_on(
        computer
            .act(&agent, "get_window_state", read, &live)
            .unwrap(),
    );
    assert_eq!(computer.lock().incarnation, 2);
    // The old pipe's names died with it; the badge reads the same.
    assert_ne!(before, after);
    assert_eq!(visible(&before), visible(&after));
}

#[test]
fn a_session_the_driver_ended_is_restarted_under_the_same_badge() {
    let temp = tempfile::tempdir().unwrap();
    let driver = fake_driver(temp.path());
    let computer = ComputerUse::with_binary(Some(driver.clone()));
    let live = |_: &str| true;
    let agent = caller("s", "Claude Code · hiring");
    let typed = json!({"pid":7,"window_id":1,"text":"hi"});
    let name_on = |result: &Value| {
        result["mcpToolResult"]["structuredContent"]["echo"]["params"]["arguments"]["session"]
            .as_str()
            .unwrap()
            .to_owned()
    };
    let before = name_on(
        &computer
            .act(&agent, "type_text", typed.clone(), &live)
            .unwrap(),
    );

    std::fs::write(driver.with_extension("end_next"), "").unwrap();
    let after = name_on(
        &computer
            .act(&agent, "type_text", typed.clone(), &live)
            .unwrap(),
    );
    assert_ne!(before, after);
    assert_eq!(visible(&after), "Claude Code · hiring");
    // Every later call keeps the fresh name; the dead one is never sent again.
    assert_eq!(
        name_on(&computer.act(&agent, "type_text", typed, &live).unwrap()),
        after
    );

    let log: Vec<Value> = std::fs::read_to_string(driver.with_extension("log"))
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    let ended: Vec<&Value> = log
        .iter()
        .filter(|message| message["params"]["name"] == "end_session")
        .collect();
    assert_eq!(
        ended.len(),
        1,
        "the dead session is ended, releasing its locks"
    );
    assert_eq!(ended[0]["params"]["arguments"]["session"], before);
    // The app stays with its session across the restart.
    let other = computer
        .act(
            &caller("t", "Other"),
            "type_text",
            json!({"pid":7,"text":"x"}),
            &live,
        )
        .unwrap_err();
    assert_eq!(other.code, APP_BUSY);
}

#[test]
fn a_session_that_cannot_be_restarted_never_points_the_agent_at_start_session() {
    let result = json!({"isError": true, "content": [{"type": "text", "text":
        "session has ended; tool call 'run_steps' was rejected. Call start_session with session \
         'x' to start it again, or use a new session label."}]});
    assert!(session_gone(&result));
    assert!(session_gone(
        &json!({"isError": true, "structuredContent": {"code": "session_not_started"}})
    ));
    assert!(!session_gone(
        &json!({"content": [{"type": "text", "text": "ok"}]})
    ));
    assert!(!SESSION_LOST_MESSAGE.contains("start_session"));
}

#[test]
fn a_missing_driver_is_reported_as_unavailable() {
    let temp = tempfile::tempdir().unwrap();
    let computer = ComputerUse::with_binary(Some(temp.path().join("missing")));
    let error = computer
        .act(&caller("s", "Agent"), "tools", json!({}), &|_: &str| true)
        .unwrap_err();
    assert_eq!(error.code, UNAVAILABLE);
    // Agents are pointed at Diri's setup, never at a terminal installer.
    assert!(error.message.contains("Settings › Agents › Computer use"));
    assert!(!error.message.contains("curl"));
    let status = computer.status(true);
    assert!(!status.installed());
    assert!(!status.ready());
}

#[test]
fn a_missing_grant_points_the_agent_at_setup_once_per_spell() {
    let temp = tempfile::tempdir().unwrap();
    let driver = fake_driver(temp.path());
    std::fs::write(driver.with_extension("ungranted"), "").unwrap();
    let computer = ComputerUse::with_binary(Some(driver));
    let error = computer
        .act(
            &caller("s", "Agent"),
            "click",
            json!({"pid":1,"x":1,"y":1}),
            &|_: &str| true,
        )
        .unwrap_err();
    assert_eq!(error.code, PERMISSIONS);
    assert!(error.message.contains("Settings › Agents › Computer use"));
    // A refused call holds no app.
    let other = computer
        .act(
            &caller("t", "Other"),
            "click",
            json!({"pid":1,"x":1,"y":1}),
            &|_: &str| true,
        )
        .unwrap_err();
    assert_eq!(other.code, PERMISSIONS);

    assert!(computer.should_nudge("s"));
    assert!(
        !computer.should_nudge("s"),
        "a retry is not a second prompt"
    );
    assert!(computer.should_nudge("t"));
}

#[test]
fn a_driver_without_grants_is_not_asked_to_act() {
    let temp = tempfile::tempdir().unwrap();
    let driver = fake_driver(temp.path());
    let grants = driver.with_extension("grants");
    std::fs::write(
        &grants,
        r#"{"accessibility":true,"screen_recording":false}"#,
    )
    .unwrap();
    let computer = ComputerUse::with_binary(Some(driver.clone()));
    let live = |_: &str| true;
    let error = computer
        .act(
            &caller("s", "Agent"),
            "click",
            json!({"pid":7,"x":1,"y":1}),
            &live,
        )
        .unwrap_err();
    assert_eq!(error.code, PERMISSIONS);
    let log = std::fs::read_to_string(driver.with_extension("log")).unwrap_or_default();
    assert!(
        !log.contains(r#""name":"click""#),
        "refused before the driver: {log}"
    );

    // Granted in System Settings: the very next call goes through.
    std::fs::write(&grants, r#"{"accessibility":true,"screen_recording":true}"#).unwrap();
    computer
        .act(
            &caller("s", "Agent"),
            "click",
            json!({"pid":7,"x":1,"y":1}),
            &live,
        )
        .unwrap();
}

#[test]
fn status_reads_version_and_grants() {
    let temp = tempfile::tempdir().unwrap();
    let driver = fake_driver(temp.path());
    let computer = ComputerUse::with_binary(Some(driver.clone()));
    let grants = driver.with_extension("grants");
    std::fs::write(
        &grants,
        r#"{"accessibility":false,"screen_recording":false}"#,
    )
    .unwrap();

    let status = computer.status(false);
    assert!(status.supported);
    assert_eq!(status.version.as_deref(), Some(TESTED_VERSION));
    assert!(!status.outdated);
    assert_eq!(status.accessibility, Some(false));
    assert_eq!(status.screen_recording, Some(false));
    assert!(!status.ready());

    std::fs::write(
        driver.with_extension("grants"),
        r#"{"accessibility":true,"screen_recording":true,"source":{"pid":1}}"#,
    )
    .unwrap();
    assert!(computer.status(false).ready());

    std::fs::write(driver.with_extension("version"), "0.35.2").unwrap();
    let old = computer.status(false);
    assert!(old.outdated);
    assert!(!old.ready(), "an outdated driver is offered an update");
}

/// A release archive holding the fake driver, as Cua publishes it.
fn fake_release(dir: &Path) -> (String, String) {
    let staging = dir.join("release");
    std::fs::create_dir_all(&staging).unwrap();
    fake_driver(&staging);
    std::fs::write(staging.join("libcua_driver_sdk.dylib"), "not needed").unwrap();
    let archive = dir.join("cua-driver-rs-darwin-universal-binary.tar.gz");
    let status = std::process::Command::new("/usr/bin/tar")
        .arg("-czf")
        .arg(&archive)
        .arg("-C")
        .arg(&staging)
        .args(["cua-driver", "libcua_driver_sdk.dylib"])
        .status()
        .unwrap();
    assert!(status.success());
    let bytes = std::fs::read(&archive).unwrap();
    let digest = {
        use sha2::{Digest, Sha256};
        Sha256::digest(&bytes)
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect::<String>()
    };
    (format!("file://{}", archive.display()), digest)
}

#[test]
fn setup_downloads_verifies_and_installs_in_the_background() {
    use std::os::unix::fs::PermissionsExt as _;
    let temp = tempfile::tempdir().unwrap();
    let (url, sha256) = fake_release(temp.path());
    let root = temp.path().join("computer-use");
    // A driver from an older setup, replaced by this one.
    std::fs::create_dir_all(root.join("0.35.0")).unwrap();
    let old = fake_driver(&root.join("0.35.0"));
    std::fs::write(old.with_extension("version"), "0.35.0").unwrap();
    let computer = ComputerUse::with_paths(
        None,
        root.clone(),
        temp.path().join("d.sock"),
        Download {
            url,
            sha256,
            team: None,
        },
    );

    let started = computer
        .setup(diri_proto::ComputerSetupAction::Install)
        .unwrap();
    let done = wait_for(|| {
        let status = computer.status(false);
        (!status.installing).then_some(status)
    });
    assert!(started.installing || done.installed());
    assert_eq!(done.install_error, None, "{:?}", done.install_log);
    assert_eq!(done.version.as_deref(), Some(TESTED_VERSION));
    assert!(!done.outdated);
    let installed = root.join(TESTED_VERSION).join("cua-driver");
    assert_eq!(
        std::fs::metadata(&installed).unwrap().permissions().mode() & 0o777,
        0o700
    );
    assert_eq!(
        std::fs::metadata(root.join(TESTED_VERSION))
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o700
    );
    assert_eq!(
        std::fs::metadata(&root).unwrap().permissions().mode() & 0o777,
        0o700
    );
    assert!(!root.join("0.35.0").exists(), "the old driver is removed");
    // Only the driver is unpacked, and nothing is left half-done.
    let leftovers: Vec<_> = std::fs::read_dir(&root)
        .unwrap()
        .flatten()
        .map(|entry| entry.file_name())
        .collect();
    assert_eq!(leftovers, vec![std::ffi::OsString::from(TESTED_VERSION)]);
    assert!(done.install_log.unwrap().contains("sha256"));
}

#[test]
fn an_outdated_driver_updates_itself_without_a_click() {
    let temp = tempfile::tempdir().unwrap();
    let (url, sha256) = fake_release(temp.path());
    let download = Download {
        url,
        sha256,
        team: None,
    };
    let old_driver = |root: &Path| {
        std::fs::create_dir_all(root.join("0.35.0")).unwrap();
        let old = fake_driver(&root.join("0.35.0"));
        std::fs::write(old.with_extension("version"), "0.35.0").unwrap();
    };

    // Settings asking for the status is enough to start it.
    let root = temp.path().join("settings");
    old_driver(&root);
    let computer = ComputerUse::with_paths(
        None,
        root.clone(),
        temp.path().join("s.sock"),
        download.clone(),
    );
    assert!(computer.status(false).installing);
    let done = wait_for(|| {
        let status = computer.status(false);
        (!status.installing).then_some(status)
    });
    assert_eq!(done.install_error, None, "{:?}", done.install_log);
    assert_eq!(done.version.as_deref(), Some(TESTED_VERSION));
    assert!(!done.outdated);

    // An Agent's call waits for the update instead of using the old driver.
    let root = temp.path().join("agent");
    old_driver(&root);
    let computer =
        ComputerUse::with_paths(None, root.clone(), temp.path().join("a.sock"), download);
    let _ = computer.act(&caller("s1", "Agent"), "tools", json!({}), &|_: &str| true);
    assert!(root.join(TESTED_VERSION).join("cua-driver").is_file());
    assert!(!root.join("0.35.0").exists());

    // Nothing to update: nothing starts.
    assert!(!computer.update_if_outdated());
}

#[test]
fn a_failed_automatic_update_is_not_retried_on_every_call() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("computer-use");
    std::fs::create_dir_all(root.join("0.35.0")).unwrap();
    let old = fake_driver(&root.join("0.35.0"));
    std::fs::write(old.with_extension("version"), "0.35.0").unwrap();
    let computer = ComputerUse::with_paths(
        None,
        root.clone(),
        temp.path().join("d.sock"),
        Download {
            url: format!("file://{}", temp.path().join("missing.tar.gz").display()),
            sha256: "0".repeat(64),
            team: None,
        },
    );
    assert!(computer.update_if_outdated());
    let failed = wait_for(|| {
        let status = computer.status(false);
        (!status.installing).then_some(status)
    });
    assert!(failed.install_error.is_some());
    // The old driver keeps working, and calls don't each start a download.
    assert!(!computer.update_if_outdated());
    assert!(root.join("0.35.0").join("cua-driver").is_file());
}

#[test]
fn a_download_that_does_not_match_is_not_used() {
    let temp = tempfile::tempdir().unwrap();
    let (url, _) = fake_release(temp.path());
    let root = temp.path().join("computer-use");
    let computer = ComputerUse::with_paths(
        None,
        root.clone(),
        temp.path().join("d.sock"),
        Download {
            url,
            sha256: "0".repeat(64),
            team: None,
        },
    );
    computer
        .setup(diri_proto::ComputerSetupAction::Install)
        .unwrap();
    let failed = wait_for(|| {
        let status = computer.status(false);
        (!status.installing).then_some(status)
    });
    assert!(!failed.installed());
    assert!(failed.install_error.unwrap().contains("didn't match"));
    assert!(std::fs::read_dir(&root).unwrap().next().is_none());

    // Unreachable: says what to do.
    let computer = ComputerUse::with_paths(
        None,
        root.clone(),
        temp.path().join("d.sock"),
        Download {
            url: format!("file://{}", temp.path().join("missing.tar.gz").display()),
            sha256: "0".repeat(64),
            team: None,
        },
    );
    computer
        .setup(diri_proto::ComputerSetupAction::Install)
        .unwrap();
    let failed = wait_for(|| {
        let status = computer.status(false);
        (!status.installing).then_some(status)
    });
    assert!(failed.install_error.unwrap().contains("connection"));
}

#[test]
fn an_unsigned_download_is_refused() {
    let temp = tempfile::tempdir().unwrap();
    let (url, sha256) = fake_release(temp.path());
    let computer = ComputerUse::with_paths(
        None,
        temp.path().join("computer-use"),
        temp.path().join("d.sock"),
        Download {
            url,
            sha256,
            team: Some("A56RVNJ69X".into()),
        },
    );
    computer
        .setup(diri_proto::ComputerSetupAction::Install)
        .unwrap();
    let failed = wait_for(|| {
        let status = computer.status(false);
        (!status.installing).then_some(status)
    });
    assert!(
        failed
            .install_error
            .unwrap()
            .contains("isn't signed by Diri's release key"),
        "a shell script is not the signed driver"
    );
}

fn wait_for<T>(mut probe: impl FnMut() -> Option<T>) -> T {
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        if let Some(value) = probe() {
            return value;
        }
        assert!(Instant::now() < deadline, "timed out");
        std::thread::sleep(Duration::from_millis(20));
    }
}

#[test]
fn versions_compare_numerically() {
    assert!(setup::older_than("0.9.0", "0.36.0"));
    assert!(setup::older_than("0.35.9", "0.36.0"));
    assert!(!setup::older_than("0.36.0", "0.36.0"));
    assert!(!setup::older_than("0.36.1-nightly.2", "0.36.0"));
    assert!(!setup::older_than("1.0.0", "0.36.0"));
}

#[test]
fn the_newest_downloaded_driver_is_used() {
    let temp = tempfile::tempdir().unwrap();
    for version in ["0.9.0", "0.36.0", "0.10.2"] {
        std::fs::create_dir_all(temp.path().join(version)).unwrap();
        fake_driver(&temp.path().join(version));
    }
    std::fs::create_dir_all(temp.path().join(".download-1")).unwrap();
    fake_driver(&temp.path().join(".download-1"));
    assert_eq!(
        setup::installed(temp.path()),
        Some(temp.path().join("0.36.0/cua-driver"))
    );
    assert_eq!(setup::installed(&temp.path().join("none")), None);
}

#[test]
fn grants_parse_from_either_shape() {
    assert_eq!(
        setup::parse_grants(br#"{"accessibility":true,"screen_recording":false}"#),
        Some((true, false))
    );
    assert_eq!(
        setup::parse_grants(
            br#"{"structuredContent":{"accessibility":false,"screen_recording":true}}"#
        ),
        Some((false, true))
    );
    assert_eq!(setup::parse_grants(b"permissions_pending: retry"), None);
}

#[test]
fn the_host_app_is_the_bundle_the_engine_ships_in() {
    assert_eq!(
        setup::app_containing(Path::new(
            "/Applications/Diri.app/Contents/Resources/bin/dirijord-rs"
        )),
        Some(PathBuf::from("/Applications/Diri.app"))
    );
    assert_eq!(
        setup::app_containing(Path::new("/Users/me/diri/target/debug/dirijord-rs")),
        None
    );
}

/// Against the real Cua Driver (`DIRI_CUA_DRIVER`, or the one setup
/// downloaded). Grants are those of whatever launched the test; with
/// `DIRI_CUA_DRIVER_SOCKET` pointing at a daemon started without grants,
/// expects them missing.
/// `cargo test -p diri-engine --lib real_driver_status -- --ignored --nocapture`
#[test]
#[ignore = "needs a real Cua Driver"]
fn real_driver_status() {
    let computer = ComputerUse::new();
    let status = computer.status(true);
    eprintln!("{status:#?}");
    assert!(status.installed());
    let expect_granted = setup::socket_override().is_none();
    assert_eq!(status.accessibility, Some(expect_granted));
    if !expect_granted {
        let error = computer
            .act(
                &caller("real", "Diri test"),
                "get_window_state",
                json!({"pid": finder_pid(), "include_screenshot": false}),
                &|_: &str| true,
            )
            .unwrap_err();
        eprintln!("{error:?}");
        assert_eq!(error.code, PERMISSIONS);
    }
    computer.shutdown();
}

fn finder_pid() -> i64 {
    let output = std::process::Command::new("pgrep")
        .args(["-x", "Finder"])
        .output()
        .unwrap();
    String::from_utf8_lossy(&output.stdout)
        .trim()
        .parse()
        .unwrap()
}

/// The real download from GitHub into a temporary directory, then the real
/// daemon in embedded mode. Grants are those of whatever launched the test.
/// `cargo test -p diri-engine --lib real_setup -- --ignored --nocapture`
#[test]
#[ignore = "downloads the real driver (~52 MB)"]
fn real_setup() {
    let temp = tempfile::tempdir().unwrap();
    // Short: Unix socket paths are capped at 104 bytes.
    let socket = PathBuf::from(format!("/tmp/diri-cua-test-{}.sock", std::process::id()));
    let computer = ComputerUse::with_paths(
        None,
        temp.path().join("computer-use"),
        socket.clone(),
        Download::default(),
    );
    let started = Instant::now();
    computer
        .setup(diri_proto::ComputerSetupAction::Install)
        .unwrap();
    let done = wait_for_long(|| {
        let status = computer.status(false);
        (!status.installing).then_some(status)
    });
    eprintln!(
        "installed in {:?}\n{}",
        started.elapsed(),
        done.install_log.clone().unwrap_or_default()
    );
    assert_eq!(done.install_error, None);
    assert_eq!(done.version.as_deref(), Some(TESTED_VERSION));
    let started = Instant::now();
    let status = computer.status(true);
    eprintln!("probe in {:?}: {status:#?}", started.elapsed());
    assert!(
        status.accessibility.is_some(),
        "the embedded daemon answered"
    );
    computer.stop_daemon();
    assert!(!socket.exists() || !setup::daemon_listening(&socket));
}

fn wait_for_long<T>(mut probe: impl FnMut() -> Option<T>) -> T {
    let deadline = Instant::now() + Duration::from_secs(600);
    loop {
        if let Some(value) = probe() {
            return value;
        }
        assert!(Instant::now() < deadline, "timed out");
        std::thread::sleep(Duration::from_millis(100));
    }
}

#[test]
fn only_focus_taking_calls_are_refused() {
    let map = |value: Value| value.as_object().cloned().unwrap();
    for (tool, args) in [
        ("click", json!({"element_token": "s1:3"})),
        ("click", json!({"pid": 1, "window_id": 2, "x": 3, "y": 4})),
        (
            "type_text",
            json!({"pid": 1, "text": "x", "delivery_mode": "background"}),
        ),
        (
            "scroll",
            json!({"pid": 1, "window_id": 2, "scope": "window"}),
        ),
        // Reads never take focus, even of the whole desktop.
        ("get_desktop_state", json!({"scope": "desktop"})),
        (
            "run_steps",
            json!({"steps": [{"click": {"pid": 1}}, {"tool": "type_text", "args": {"pid": 1, "text": "x"}}]}),
        ),
    ] {
        assert_eq!(takes_focus(tool, &map(args.clone())), None, "{tool} {args}");
    }
    for (tool, args) in [
        ("activate_app", json!({"pid": 1})),
        ("move_cursor", json!({"x": 1, "y": 1, "scope": "desktop"})),
        ("drag", json!({"target": {"kind": "desktop"}})),
    ] {
        assert!(
            takes_focus(tool, &map(args.clone())).is_some(),
            "{tool} {args}"
        );
    }
    // The brief foreground rung gives focus back: it is gated by the
    // person's setting, not refused outright.
    for (tool, args) in [
        (
            "set_window_state",
            json!({"pid": 1, "window_id": 2, "action": "zoom", "delivery_mode": "foreground"}),
        ),
        (
            "run_steps",
            json!({"steps": [{"tool": "hotkey", "args": {"pid": 1, "window_id": 2, "keys": ["cmd", "shift", "g"], "delivery_mode": "foreground"}}]}),
        ),
    ] {
        assert_eq!(takes_focus(tool, &map(args.clone())), None, "{tool} {args}");
        assert!(uses_foreground(tool, &map(args.clone())), "{tool} {args}");
    }
    assert!(!uses_foreground(
        "click",
        &map(json!({"pid": 1, "delivery_mode": "background"}))
    ));
    assert!(!uses_foreground(
        "get_window_state",
        &map(json!({"pid": 1, "window_id": 2, "delivery_mode": "foreground"}))
    ));
}

#[test]
fn foreground_follows_the_setting_and_each_sessions_answer() {
    let mut foreground = Foreground::default();
    let open = |_: &str| Some("1:0".to_owned());
    // Off by default: refused, pointing at the setting.
    match foreground.gate("a", "1:0") {
        Gate::Refuse(reason) => assert!(reason.contains("Foreground actions"), "{reason}"),
        gate => panic!("{gate:?}"),
    }
    assert!(foreground.allowed().is_empty());

    // Always: allowed, and recorded so the app can mark and revoke it.
    foreground.configure(ComputerForeground::Always);
    assert_eq!(foreground.gate("a", "1:0"), Gate::Allow);
    assert_eq!(foreground.allowed(), ["a"]);
    // A revoked session is refused for the rest of its life.
    foreground.revoke(Some("a"), &open);
    assert!(matches!(foreground.gate("a", "1:0"), Gate::Refuse(_)));
    assert!(foreground.allowed().is_empty());
    assert_eq!(foreground.gate("b", "1:0"), Gate::Allow);

    // Stricter: Ask takes back what Always gave, keeps refusals.
    foreground.configure(ComputerForeground::Ask);
    assert!(matches!(foreground.gate("a", "1:0"), Gate::Refuse(_)));
    assert_eq!(foreground.gate("b", "1:0"), Gate::Ask);
    // Only an open question can be answered.
    assert!(!foreground.answer("b", true));
    foreground.asking.insert("b".into(), "1:0".into());
    foreground.asking.insert("c".into(), "1:0".into());
    // Saving the same setting again leaves open questions open.
    foreground.configure(ComputerForeground::Ask);
    assert_eq!(foreground.asking.len(), 2);
    assert!(foreground.answer("b", true));
    assert!(!foreground.answer("b", false), "answered once");
    assert!(foreground.answer("c", false));
    assert_eq!(foreground.gate("b", "1:0"), Gate::Allow);
    assert!(matches!(foreground.gate("c", "1:0"), Gate::Refuse(_)));
    // Another session is asked on its own.
    assert_eq!(foreground.gate("d", "1:0"), Gate::Ask);

    // A grant lasts as long as its session...
    foreground.prune(&|id: &str| (id != "b").then(|| "1:0".to_owned()));
    assert_eq!(foreground.gate("b", "1:0"), Gate::Ask);
    // ...and as long as the Agent it was given to: a new life, after the
    // Agent quit to its shell or the session was resumed, starts fresh,
    // refusals included.
    foreground.asking.insert("b".into(), "1:0".into());
    assert!(foreground.answer("b", true));
    let next = |_: &str| Some("1:1".to_owned());
    foreground.prune(&next);
    assert!(foreground.allowed().is_empty());
    assert_eq!(foreground.gate("b", "1:1"), Gate::Ask);
    assert_eq!(foreground.gate("c", "1:1"), Gate::Ask);

    // Revoke all ends every grant and every open question.
    foreground.asking.insert("b".into(), "1:1".into());
    assert!(foreground.answer("b", true));
    foreground.asking.insert("e".into(), "1:1".into());
    foreground.revoke(None, &next);
    assert!(matches!(foreground.gate("b", "1:1"), Gate::Refuse(_)));
    assert!(matches!(foreground.gate("e", "1:1"), Gate::Refuse(_)));
    assert!(foreground.asking.is_empty());

    // Off forgets everything: turning it on again starts fresh.
    foreground.configure(ComputerForeground::Off);
    foreground.configure(ComputerForeground::Ask);
    assert_eq!(foreground.gate("b", "1:1"), Gate::Ask);
}

#[test]
fn pixel_actions_are_recognised_in_batches() {
    let map = |value: Value| value.as_object().cloned().unwrap();
    assert!(moves_pointer(
        "click",
        &map(json!({"element_token": "s1:3"}))
    ));
    assert!(moves_pointer(
        "type_text",
        &map(json!({"pid": 1, "x": 3, "y": 4, "text": "x"}))
    ));
    assert!(moves_pointer(
        "run_steps",
        &map(json!({"steps": [{"tool": "drag", "args": {}}]}))
    ));
    assert!(moves_pointer(
        "run_steps",
        &map(json!({"steps": [{"double_click": {"pid": 1}}]}))
    ));
    assert!(!moves_pointer(
        "type_text",
        &map(json!({"element_token": "s1:3", "text": "x"}))
    ));
    assert!(!moves_pointer(
        "press_key",
        &map(json!({"pid": 1, "key": "return"}))
    ));
}

#[test]
fn pointer_actions_wait_for_a_typing_pause() {
    use std::cell::Cell;
    // Not typing: no wait at all.
    let slept = Cell::new(Duration::ZERO);
    let waited = wait_for_typing_pause(
        || Some(Duration::from_secs(3)),
        |nap| slept.set(slept.get() + nap),
    );
    assert_eq!((waited, slept.get()), (Duration::ZERO, Duration::ZERO));

    // Typing: wait out the rest of the quiet window, then go. Idle time grows
    // with the sleeps, as it would on a real clock.
    let clock = Cell::new(Duration::from_millis(100));
    let waited = wait_for_typing_pause(|| Some(clock.get()), |nap| clock.set(clock.get() + nap));
    assert_eq!(waited, TYPING_QUIET - Duration::from_millis(100));

    // Typing without pause: give up at the cap instead of starving the Agent.
    let waited = wait_for_typing_pause(|| Some(Duration::ZERO), |_| {});
    assert_eq!(waited, TYPING_WAIT_CAP);

    // No keyboard to read: go at once.
    assert_eq!(
        wait_for_typing_pause(|| None, |_| panic!("slept")),
        Duration::ZERO
    );
}

#[cfg(target_os = "macos")]
#[test]
fn the_keyboard_idle_time_is_readable_without_a_grant() {
    assert!(keyboard_idle().is_some());
}

#[test]
fn a_foreground_action_waits_for_the_persons_answer() {
    let temp = tempfile::tempdir().unwrap();
    let computer = ComputerUse::with_binary(Some(fake_driver(temp.path())));
    let events = crate::events::EventBus::new();
    let stream = events.subscribe(
        None,
        crate::events::Filter::new(
            None,
            Some(vec![
                diri_proto::EventName::COMPUTER_FOREGROUND_REQUESTED.to_owned(),
                diri_proto::EventName::COMPUTER_FOREGROUND_CHANGED.to_owned(),
            ]),
        ),
    );
    computer.set_events(events);
    // Each session's current Agent life; absent once it closes.
    let lives = Arc::new(Mutex::new(HashMap::<String, String>::from_iter(
        ["a", "b", "c", "d"].map(|id| (id.to_owned(), "1:0".to_owned())),
    )));
    computer.set_life({
        let lives = Arc::clone(&lives);
        Box::new(move |id: &str| lives.lock().unwrap().get(id).cloned())
    });
    let live = |_: &str| true;
    let click = json!({"pid": 4242, "window_id": 1, "x": 5, "y": 5, "delivery_mode": "foreground"});

    // Off: refused before the driver sees it, pointing at the setting.
    let refused = computer
        .act(&caller("a", "Codex · mail"), "click", click.clone(), &live)
        .unwrap_err();
    assert_eq!(refused.code, FOREGROUND_DENIED);
    assert!(
        refused.message.contains("Foreground actions"),
        "{}",
        refused.message
    );

    // Ask: the call waits; the person allows; the driver gets the rung.
    computer.configure_foreground(ComputerForeground::Ask);
    let acting = {
        let computer = computer.clone();
        let click = click.clone();
        std::thread::spawn(move || {
            computer.act(&caller("a", "Codex · mail"), "click", click, &|_: &str| {
                true
            })
        })
    };
    let asked = stream
        .recv(Duration::from_secs(10))
        .expect("a foreground request");
    assert_eq!(
        asked.name,
        diri_proto::EventName::COMPUTER_FOREGROUND_REQUESTED
    );
    assert!(computer.answer_foreground("a", true));
    let done = acting.join().unwrap().unwrap();
    let echo = &done["mcpToolResult"]["structuredContent"]["echo"];
    assert_eq!(echo["params"]["arguments"]["delivery_mode"], "foreground");
    let changed = stream.recv(Duration::from_secs(10)).expect("grant change");
    assert_eq!(
        changed.name,
        diri_proto::EventName::COMPUTER_FOREGROUND_CHANGED
    );
    assert_eq!(computer.foreground_sessions(), ["a"]);
    // Allowed for the rest of the session: no second question.
    computer
        .act(&caller("a", "Codex · mail"), "click", click.clone(), &live)
        .unwrap();
    // Persistent focus stays refused whatever the setting.
    computer.configure_foreground(ComputerForeground::Always);
    let kept = computer
        .act(
            &caller("a", "Codex · mail"),
            "bring_to_front",
            json!({"pid": 4242, "window_id": 1}),
            &live,
        )
        .unwrap_err();
    assert_eq!(kept.code, FOREGROUND_DENIED);
    assert!(kept.message.contains("never"), "{}", kept.message);

    // Nobody answers: refused once the wait runs out.
    computer.configure_foreground(ComputerForeground::Ask);
    computer.set_foreground_ask_timeout(Duration::from_millis(50));
    let unanswered = computer
        .act(
            &caller("b", "Claude · upload"),
            "click",
            click.clone(),
            &live,
        )
        .unwrap_err();
    assert_eq!(unanswered.code, FOREGROUND_DENIED);
    assert!(
        unanswered.message.contains("did not answer"),
        "{}",
        unanswered.message
    );
    assert!(
        !computer.answer_foreground("b", true),
        "a late answer is dropped"
    );

    // An ended session's grant goes with it.
    computer.configure_foreground(ComputerForeground::Always);
    computer
        .act(
            &caller("c", "Claude · upload"),
            "click",
            json!({"pid": 5151, "window_id": 1, "x": 5, "y": 5, "delivery_mode": "foreground"}),
            &live,
        )
        .unwrap();
    computer
        .act(&caller("a", "Codex · mail"), "click", click.clone(), &live)
        .unwrap();
    assert_eq!(computer.foreground_sessions(), ["a", "c"]);
    // The Agent quits to its shell: its grant goes with it.
    lives.lock().unwrap().insert("c".into(), "1:1".into());
    assert_eq!(computer.foreground_sessions(), ["a"]);
    // The session closes: its grant goes too.
    lives.lock().unwrap().remove("a");
    assert!(computer.foreground_sessions().is_empty());

    // A tab closed while its Agent waits for the answer: refused at once,
    // not asked again.
    computer.configure_foreground(ComputerForeground::Ask);
    computer.set_foreground_ask_timeout(Duration::from_secs(30));
    let waiting = {
        let computer = computer.clone();
        let click = click.clone();
        std::thread::spawn(move || {
            computer.act(
                &caller("d", "Claude · upload"),
                "click",
                click,
                &|_: &str| true,
            )
        })
    };
    let asked = std::iter::from_fn(|| stream.recv(Duration::from_secs(10)))
        .find(|event| {
            event.name == diri_proto::EventName::COMPUTER_FOREGROUND_REQUESTED
                && event.session_id.as_deref() == Some("d")
        })
        .expect("a request");
    assert_eq!(asked.session_id.as_deref(), Some("d"));
    let started = Instant::now();
    lives.lock().unwrap().remove("d");
    computer.forget_foreground("d");
    let closed = waiting.join().unwrap().unwrap_err();
    assert_eq!(closed.code, FOREGROUND_DENIED);
    assert!(closed.message.contains("closed"), "{}", closed.message);
    assert!(started.elapsed() < Duration::from_secs(10));
    while let Some(event) = stream.recv(Duration::from_millis(100)) {
        assert_ne!(
            event.name,
            diri_proto::EventName::COMPUTER_FOREGROUND_REQUESTED,
            "a closed session is not asked again"
        );
    }
}

#[test]
fn only_a_learning_session_has_its_actions_recorded() {
    let temp = tempfile::tempdir().unwrap();
    let computer = ComputerUse::with_paths(
        Some(fake_driver(temp.path())),
        temp.path().join("root"),
        temp.path().join("cua-driver.sock"),
        Download::default(),
    );
    let live = |_: &str| true;
    let learner = caller("s-learn", "Codex · learn");
    let other = caller("s-other", "Claude · other");
    let learned = computer
        .skills(
            Some(&learner),
            "learn",
            &json!({"app": "com.apple.TextEdit", "goal": "Type a note"}),
            &live,
        )
        .unwrap();
    assert_eq!(learned["app"]["bundle_id"], "com.apple.TextEdit");

    computer
        .act(&learner, "type_text", json!({"text": "hello"}), &live)
        .unwrap();
    computer
        .act(&other, "type_text", json!({"text": "not mine"}), &live)
        .unwrap();
    let trace = computer
        .skills(Some(&learner), "trace", &json!({}), &live)
        .unwrap();
    let steps = trace["steps"].as_array().unwrap();
    assert_eq!(steps.len(), 1, "{trace}");
    assert_eq!(steps[0]["args"]["text"], "hello");
    assert!(
        computer
            .skills(Some(&other), "trace", &json!({}), &live)
            .is_err()
    );
    computer.end_skill_learning("s-learn");
    assert!(
        computer
            .skills(Some(&learner), "trace", &json!({}), &live)
            .is_err()
    );
    // Settings lists without a session.
    let listed = computer.skills(None, "summary", &json!({}), &live).unwrap();
    assert_eq!(listed["apps"], json!([]));
}

/// Opt-in live check against the real driver and a throwaway accessory probe
/// app (never the person's apps): learn a 3-step skill, save it (verified),
/// "update" the app so the first button is renamed, watch the run fail with
/// a repair payload, repair it, then run three items.
///
/// `DIRI_LIVE_CUA_DRIVER=<path to cua-driver>` and
/// `DIRI_LIVE_SKILLS_PROBE=<dir with build.sh and SkillProbe.app>`. Must run
/// from a process that holds Accessibility (a Diri terminal). The probe is
/// killed and the temporary skills store removed at the end.
#[test]
#[ignore = "drives a real Cua Driver and a probe app"]
fn live_app_skills_round_trip() {
    use std::process::Command;
    let driver =
        PathBuf::from(std::env::var("DIRI_LIVE_CUA_DRIVER").expect("DIRI_LIVE_CUA_DRIVER"));
    let probe_dir =
        PathBuf::from(std::env::var("DIRI_LIVE_SKILLS_PROBE").expect("DIRI_LIVE_SKILLS_PROBE"));
    const BUNDLE: &str = "dev.diri.skillprobe";
    let launch = |version: &str, title: &str| {
        let built = Command::new(probe_dir.join("build.sh"))
            .args([version, title])
            .status()
            .unwrap();
        assert!(built.success());
        let child = Command::new(probe_dir.join("SkillProbe.app/Contents/MacOS/probe"))
            .spawn()
            .unwrap();
        std::thread::sleep(Duration::from_millis(1500));
        child
    };
    let temp = tempfile::tempdir().unwrap();
    // Laid out as setup installs it, so Diri starts and stops its own daemon.
    let installed = temp.path().join("root").join(TESTED_VERSION);
    std::fs::create_dir_all(&installed).unwrap();
    std::os::unix::fs::symlink(&driver, installed.join("cua-driver")).unwrap();
    let computer = ComputerUse::with_paths(
        None,
        temp.path().join("root"),
        PathBuf::from("/tmp/diri-skl/s.sock"),
        Download::default(),
    );
    let live = |_: &str| true;
    let me = caller("s-live", "Diri · skills probe");
    let mut probe = launch("1.0", "Add Item");

    // Learning pass, as an Agent would do it.
    let learning = Instant::now();
    computer
        .skills(
            Some(&me),
            "learn",
            &json!({"app": BUNDLE, "goal": "Add an item with a title"}),
            &live,
        )
        .unwrap();
    let windows = computer
        .act(&me, "list_windows", json!({"app": BUNDLE}), &live)
        .unwrap();
    let window = &windows["mcpToolResult"]["structuredContent"]["windows"][0];
    let (pid, window_id) = (
        window["pid"].as_i64().unwrap(),
        window["window_id"].as_i64().unwrap(),
    );
    let read = computer
        .act(
            &me,
            "get_window_state",
            json!({"pid": pid, "window_id": window_id, "include_screenshot": false}),
            &live,
        )
        .unwrap();
    let state = &read["mcpToolResult"]["structuredContent"];
    let snapshot = state["snapshot_id"].as_str().unwrap().to_owned();
    let tree = state["tree_markdown"].as_str().unwrap().to_owned();
    eprintln!("tree:\n{tree}");
    let row = |role: &str, label: &str| -> String {
        let line = tree
            .lines()
            .find(|line| {
                line.contains(role) && line.contains(&format!("\"{label}\""))
                    || line.contains(role) && line.contains(&format!("({label})"))
            })
            .unwrap_or_else(|| panic!("no {role} {label}"));
        let index = line.split('[').nth(1).unwrap().split(']').next().unwrap();
        format!("{snapshot}:{index}")
    };
    let add = row("AXButton", "Add Item");
    let save_before: i64 = row("AXButton", "Save")
        .rsplit(':')
        .next()
        .unwrap()
        .parse()
        .unwrap();
    computer
        .act(
            &me,
            "click",
            json!({"element_token": add, "pid": pid, "window_id": window_id}),
            &live,
        )
        .unwrap();
    // The field only takes a token once enabled: read again, as a diff.
    let reread = computer
        .act(
            &me,
            "get_window_state",
            json!({"pid": pid, "window_id": window_id, "include_screenshot": false, "since": "latest"}),
            &live,
        )
        .unwrap();
    let state = &reread["mcpToolResult"]["structuredContent"];
    eprintln!(
        "reread: {}",
        state["tree_diff"]
            .as_str()
            .or(state["tree_markdown"].as_str())
            .unwrap_or("")
    );
    let snapshot = state["snapshot_id"].as_str().unwrap().to_owned();
    let tree = state["tree_diff"]
        .as_str()
        .or(state["tree_markdown"].as_str())
        .unwrap()
        .to_owned();
    let row = |role: &str, label: &str| -> String {
        let line = tree
            .lines()
            .find(|line| line.contains(role) && line.contains(label) && line.contains('['))
            .unwrap_or_else(|| panic!("no {role} {label} in {tree}"));
        let index = line.split('[').nth(1).unwrap().split(']').next().unwrap();
        format!("{snapshot}:{index}")
    };
    let field = row("AXTextField", "Title");
    let save = tree
        .lines()
        .find(|line| line.contains("AXButton") && line.contains("Save") && line.contains('['))
        .map_or_else(
            || {
                // Unchanged but shifted: follow the `reindexed: [a-b] -> [c-d]` line.
                let shift = tree
                    .lines()
                    .filter_map(|line| line.strip_prefix("reindexed: ["))
                    .filter_map(|run| {
                        let (old, new) = run.split_once("] -> [")?;
                        let (a, b) = old.split_once('-')?;
                        let (c, _) = new.split_once('-')?;
                        let (a, b, c): (i64, i64, i64) =
                            (a.parse().ok()?, b.parse().ok()?, c.parse().ok()?);
                        (a..=b).contains(&save_before).then_some(c - a)
                    })
                    .next()
                    .unwrap_or(0);
                format!("{snapshot}:{}", save_before + shift)
            },
            |_| row("AXButton", "Save"),
        );
    for (tool, args) in [
        (
            "set_value",
            json!({"element_token": field, "value": "Milk", "pid": pid, "window_id": window_id}),
        ),
        (
            "click",
            json!({"element_token": save, "pid": pid, "window_id": window_id}),
        ),
    ] {
        let result = computer.act(&me, tool, args, &live).unwrap();
        eprintln!("{tool}: {}", result["mcpToolResult"]["content"][0]["text"]);
    }
    let learn_ms = learning.elapsed().as_millis();
    let trace = computer
        .skills(Some(&me), "trace", &json!({}), &live)
        .unwrap();
    eprintln!("trace: {trace:#}");
    let mut steps = trace["steps"].as_array().unwrap().clone();
    assert_eq!(steps.len(), 3);
    steps[1]["args"]["value"] = json!("{title}");
    steps[2]["expect"] = json!([{"text": "{title}"}]);
    let mut skill = json!({
        "name": "add_item",
        "goal": "Add an item with a title",
        "params": [{"name": "title", "type": "string", "description": "Item title"}],
        "steps": steps,
    });
    let saved = computer
        .skills(
            Some(&me),
            "save",
            &json!({"skill": skill, "example_args": {"title": "Milk"}}),
            &live,
        )
        .unwrap();
    eprintln!("save: {saved:#}");
    assert_eq!(saved["saved"], true, "{saved:#}");
    assert_eq!(saved["status"], "verified");

    // The app "updates": its first button is renamed and its version moves.
    let _ = probe.kill();
    let _ = probe.wait();
    probe = launch("1.1", "New Item");
    let broken = computer
        .skills(
            Some(&me),
            "run",
            &json!({"app": BUNDLE, "skill": "add_item", "args": {"title": "Eggs"}}),
            &live,
        )
        .unwrap();
    let mut shown = broken.clone();
    shown["saved_skill"] = json!("(elided)");
    eprintln!("broken run: {shown:#}");
    assert_eq!(broken["ok"], false);
    assert_eq!(broken["failed_step"], 0);

    // Repair, as the calling Agent would.
    skill = broken["saved_skill"].clone();
    skill["steps"][0]["args"]["name"] = json!("New Item");
    let repaired = computer
        .skills(
            Some(&me),
            "save",
            &json!({"skill": skill, "example_args": {"title": "Bread"}}),
            &live,
        )
        .unwrap();
    eprintln!("repair save: {repaired:#}");
    assert_eq!(repaired["saved"], true);
    assert_eq!(repaired["version"], 2);

    let batch = computer
        .skills(
            Some(&me),
            "run",
            &json!({"app": BUNDLE, "skill": "add_item",
                    "args_list": [{"title": "Tea"}, {"title": "Jam"}, {"title": "Rice"}]}),
            &live,
        )
        .unwrap();
    eprintln!("batch: {batch:#}");
    assert_eq!(batch["ok"], true);
    let history = computer
        .skills(
            None,
            "history",
            &json!({"app": BUNDLE, "skill": "add_item"}),
            &live,
        )
        .unwrap();
    eprintln!("history: {history:#}");
    eprintln!(
        "LEARN_MS={learn_ms} VERIFY_MS={} REPAIR_VERIFY_MS={} BATCH_MS={} BROKEN_MS={}",
        saved["verify_ms"], repaired["verify_ms"], batch["duration_ms"], broken["duration_ms"]
    );
    let _ = probe.kill();
    let _ = probe.wait();
    computer.shutdown();
}
