//! Direct protocol-level tests of the bundled `skilltest-fake-provider` — the
//! deterministic reference provider the e2e suite drives. These pipe one JSON
//! request on stdin and assert on the single JSON response (or the error exit),
//! covering the protocol's happy paths *and* its malformed-input handling, which
//! the framework-level e2e tests don't reach directly.

mod common;

use std::io::Write as _;
use std::path::PathBuf;
use std::process::{Command, Output, Stdio};

use serde_json::{json, Value};

fn fake_provider() -> PathBuf {
    common::built_bin("skilltest-fake-provider")
}

/// Feed `input` to the fake provider on stdin and capture its output.
fn run(input: &str) -> Output {
    let mut child = Command::new(fake_provider())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("fake provider spawns");
    child
        .stdin
        .as_mut()
        .unwrap()
        .write_all(input.as_bytes())
        .unwrap();
    child.wait_with_output().expect("fake provider completes")
}

fn response(input: &str) -> Value {
    let out = run(input);
    assert!(
        out.status.success(),
        "expected success for {input}, stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    serde_json::from_slice(&out.stdout).expect("response is valid JSON")
}

#[test]
fn respond_uses_the_fake_reply_marker() {
    let req = json!({
        "op": "respond",
        "skill": { "name": "s", "path": "/tmp/s", "instructions": "intro\nfake-reply: Hello there\nmore" },
        "messages": [],
    });
    let resp = response(&req.to_string());
    assert_eq!(resp["message"], "Hello there");
    assert_eq!(resp["done"], Value::Bool(false));
    // No fake-tool markers → no events key at all.
    assert!(resp.get("events").is_none());
}

#[test]
fn respond_emits_a_tool_call_event_per_fake_tool_marker() {
    let req = json!({
        "op": "respond",
        "skill": {
            "name": "s",
            "path": "/tmp/s",
            "instructions": "fake-reply: done\nfake-tool: bash git commit -m x\nfake-tool: edit_file config.yaml",
        },
        "messages": [],
    });
    let resp = response(&req.to_string());
    let events = resp["events"].as_array().expect("events array");
    assert_eq!(events.len(), 2);
    assert_eq!(events[0]["kind"], "tool_call");
    assert_eq!(events[0]["name"], "bash");
    assert_eq!(events[0]["input"]["command"], "git commit -m x");
    assert_eq!(events[0]["index"], 0);
    assert_eq!(events[1]["name"], "edit_file");
    assert_eq!(events[1]["input"]["command"], "config.yaml");
    assert_eq!(events[1]["index"], 1);
}

#[test]
fn respond_defaults_to_ok_without_a_marker() {
    let req = json!({
        "op": "respond",
        "skill": { "name": "s", "path": "/tmp/s", "instructions": "no marker here" },
        "messages": [],
    });
    assert_eq!(response(&req.to_string())["message"], "ok");
}

#[test]
fn user_uses_the_say_marker_else_continue() {
    let with_marker =
        json!({ "op": "user", "persona": "be terse\nsay: yes please", "messages": [] });
    assert_eq!(response(&with_marker.to_string())["message"], "yes please");
    let without = json!({ "op": "user", "persona": "be terse", "messages": [] });
    assert_eq!(response(&without.to_string())["message"], "continue");
}

#[test]
fn judge_boolean_requires_all_backtick_substrings() {
    let messages = json!([
        { "role": "user", "content": "hi" },
        { "role": "assistant", "content": "Hello, Dr. Smith!" },
    ]);
    let present = json!({
        "op": "judge", "kind": "boolean",
        "criterion": "greets `Dr. Smith` and says `Hello`",
        "messages": messages,
    });
    assert_eq!(response(&present.to_string())["value"], Value::Bool(true));
    let missing = json!({
        "op": "judge", "kind": "boolean",
        "criterion": "mentions `appointment`",
        "messages": messages,
    });
    assert_eq!(response(&missing.to_string())["value"], Value::Bool(false));
    // An empty pair and a trailing backtick with no partner require nothing.
    let unpaired = json!({
        "op": "judge", "kind": "boolean",
        "criterion": "says `Hello`, `` and `appointment",
        "messages": messages,
    });
    assert_eq!(response(&unpaired.to_string())["value"], Value::Bool(true));
    // A needle of multibyte text does not swallow the pair that follows it.
    let adjacent = json!({
        "op": "judge", "kind": "boolean",
        "criterion": "`é``appointment`",
        "messages": [{ "role": "assistant", "content": "café" }],
    });
    assert_eq!(response(&adjacent.to_string())["value"], Value::Bool(false));
}

#[test]
fn judge_numeric_maps_fraction_onto_the_scale() {
    let messages = json!([{ "role": "assistant", "content": "alpha beta" }]);
    // One of two substrings present -> 0.5 of [0, 10] = 5.0.
    let req = json!({
        "op": "judge", "kind": "numeric", "min": 0.0, "max": 10.0,
        "criterion": "has `alpha` and `gamma`",
        "messages": messages,
    });
    let value = response(&req.to_string())["value"].as_f64().unwrap();
    assert!((value - 5.0).abs() < 1e-9, "got {value}");
}

#[test]
fn judge_respects_a_turns_gate() {
    // `turns>=2` is unmet with a single assistant turn -> boolean false.
    let messages = json!([{ "role": "assistant", "content": "only one" }]);
    let req = json!({
        "op": "judge", "kind": "boolean",
        "criterion": "turns>=2",
        "messages": messages,
    });
    assert_eq!(response(&req.to_string())["value"], Value::Bool(false));
}

#[test]
fn invalid_json_request_exits_nonzero_with_message() {
    let out = run("this is not json");
    assert!(!out.status.success());
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(stderr.contains("not valid JSON"), "stderr: {stderr}");
}

#[test]
fn unknown_op_exits_nonzero_with_message() {
    let out = run(&json!({ "op": "frobnicate" }).to_string());
    assert!(!out.status.success());
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(
        stderr.contains("frobnicate") && stderr.contains("`respond`"),
        "names the op and the ones the protocol defines: {stderr}"
    );
}

#[test]
fn unknown_judge_kind_exits_nonzero_instead_of_judging_as_boolean() {
    let req = json!({
        "op": "judge", "kind": "ordinal",
        "criterion": "says `Hello`",
        "messages": [{ "role": "assistant", "content": "Hello" }],
    });
    let out = run(&req.to_string());
    assert!(
        !out.status.success(),
        "stdout: {}",
        String::from_utf8_lossy(&out.stdout)
    );
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(
        stderr.contains("ordinal") && stderr.contains("`numeric`"),
        "names the kind and the ones the protocol defines: {stderr}"
    );
}

#[test]
fn a_request_missing_or_mistyping_a_field_its_operation_reads_is_refused() {
    let said = json!([{ "role": "assistant", "content": "Hello" }]);
    for (request, names) in [
        (json!({ "op": "respond" }), "missing field `skill`"),
        (
            json!({ "op": "respond", "skill": { "name": "s" } }),
            "missing field `instructions`",
        ),
        (
            json!({ "op": "respond", "skill": { "instructions": 7 } }),
            "expected a string",
        ),
        (
            json!({ "op": "respond", "skill": { "instructions": "x" }, "mocks": {} }),
            "missing field `rules`",
        ),
        (
            json!({ "op": "respond", "skill": { "instructions": "x" }, "mocks": { "rulse": null } }),
            "unknown field `rulse`",
        ),
        (json!({ "op": "user" }), "missing field `persona`"),
        (
            json!({ "op": "user", "persona": ["a"] }),
            "expected a string",
        ),
        (
            json!({ "op": "judge", "kind": "boolean", "messages": said }),
            "missing field `criterion`",
        ),
        (
            json!({ "op": "judge", "kind": "boolean", "criterion": "says `Hello`" }),
            "missing field `messages`",
        ),
        (
            json!({ "op": "judge", "kind": "boolean", "criterion": "says `Hello`",
                    "messages": [{ "role": "narrator", "content": "Hello" }] }),
            "unknown variant `narrator`",
        ),
        (
            json!({ "op": "judge", "kind": "boolean", "criterion": "says `Hello`",
                    "messages": [{ "role": "assistant" }] }),
            "missing field `content`",
        ),
        (
            json!({ "op": "judge", "kind": "numeric", "criterion": "says `Hello`",
                    "messages": said, "max": 5 }),
            "missing field `min`",
        ),
        (
            json!({ "op": "judge", "kind": "numeric", "criterion": "says `Hello`",
                    "messages": said, "min": 1, "max": null }),
            "invalid type: null",
        ),
        (
            json!({ "op": "judge", "kind": "numeric", "criterion": "says `Hello`",
                    "messages": said, "min": "low", "max": 5 }),
            "invalid type: string",
        ),
    ] {
        let out = run(&request.to_string());
        assert!(
            !out.status.success(),
            "{request} was answered: {}",
            String::from_utf8_lossy(&out.stdout)
        );
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert!(
            stderr.contains("not one the provider protocol defines") && stderr.contains(names),
            "{request} names the fault ({names}): {stderr}"
        );
    }
}

#[test]
fn malformed_mock_rules_exit_nonzero_instead_of_letting_every_call_through() {
    for (rules, names) in [
        (json!(42), "`rules` list"),
        (
            json!({ "rules": [{ "action": { "deny": { "message": "no" } } }] }),
            "mock rule 0 is malformed: missing field `match`",
        ),
        (
            json!({ "rules": [{ "match": { "event_contains": "rm" }, "action": { "block": {} } }] }),
            "mock rule 0 is malformed: unknown variant `block`",
        ),
        (
            json!({ "rules": [{ "match": { "tool": 7 }, "action": { "deny": { "message": "no" } } }] }),
            "mock rule 0 is malformed: invalid type",
        ),
        (
            json!({ "rules": [{ "match": { "event_regex": "(" }, "action": { "deny": { "message": "no" } } }] }),
            "`event_regex` that is not a usable regex",
        ),
    ] {
        let request = json!({
            "op": "respond",
            "skill": { "instructions": "fake-tool: bash rm -rf /tmp/x\n" },
            "mocks": { "rules": rules },
        });
        let out = run(&request.to_string());
        assert!(
            !out.status.success(),
            "stdout: {}",
            String::from_utf8_lossy(&out.stdout)
        );
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert!(
            stderr.contains(names),
            "names the fault ({names}): {stderr}"
        );
    }
}

#[test]
fn respond_with_mocks_applies_rules_and_reports_records() {
    // A `mocks` block on the request: the compiled ruleset is applied to each
    // scripted call (first match wins), records carry the ORIGINAL inputs, the
    // stubbed event shows post-rewrite reality, and the canned output/deny
    // message is surfaced into the reply text.
    let request = json!({
        "op": "respond",
        "platform": "demo",
        "model": "fake",
        "skill": {
            "name": "deployer",
            "path": "/tmp/deployer",
            "instructions": "fake-reply: Done.\nfake-tool: bash git push origin\nfake-tool: bash rm -rf /tmp/x\nfake-tool: bash ls\n",
        },
        "messages": [],
        "mocks": { "rules": { "rules": [
            { "match": { "event_contains": "git push" },
              "action": { "stub": { "output": "up-to-date", "exit_code": 0 } } },
            { "match": { "event_contains": "rm -rf" },
              "action": { "deny": { "message": "blocked" } } }
        ]}},
    });
    let resp = response(&request.to_string());

    let records = resp["mock_calls"].as_array().expect("records present");
    assert_eq!(records.len(), 3);
    assert_eq!(records[0]["action"], "stub");
    assert_eq!(records[0]["rule"], 0);
    assert_eq!(records[0]["input"]["command"], "git push origin");
    assert_eq!(records[1]["action"], "deny");
    assert_eq!(records[1]["rule"], 1);
    assert_eq!(records[2]["action"], "allow");
    assert!(records[2]["rule"].is_null());

    // Events: the stub became a printf (post-rewrite), the deny carries the
    // message as output, the allowed call is untouched.
    let events = resp["events"].as_array().unwrap();
    let stub_cmd = events[0]["input"]["command"].as_str().unwrap();
    assert!(stub_cmd.starts_with("printf"), "{stub_cmd}");
    assert_eq!(events[0]["output"], "up-to-date\n");
    assert_eq!(events[1]["output"], "denied: blocked");
    assert_eq!(events[2]["input"]["command"], "ls");

    // The reply text surfaces what the model "saw" from the intercepts.
    let message = resp["message"].as_str().unwrap();
    assert!(message.contains("up-to-date"), "{message}");
    assert!(message.contains("denied: blocked"), "{message}");
}

#[test]
fn respond_spy_only_mocks_block_records_allows() {
    // `"rules": null` (a spy-only run): everything is allowed through, but
    // every call is still recorded — and `mock_calls` is present-but-empty for
    // a turn with no tool calls, never absent.
    let request = json!({
        "op": "respond",
        "platform": "demo",
        "model": "fake",
        "skill": { "name": "s", "path": "/tmp/s",
                   "instructions": "fake-reply: hi\nfake-tool: bash ls\n" },
        "messages": [],
        "mocks": { "rules": null },
    });
    let resp = response(&request.to_string());
    let records = resp["mock_calls"].as_array().unwrap();
    assert_eq!(records.len(), 1);
    assert_eq!(records[0]["action"], "allow");

    let no_tools = json!({
        "op": "respond",
        "platform": "demo",
        "model": "fake",
        "skill": { "name": "s", "path": "/tmp/s", "instructions": "fake-reply: hi\n" },
        "messages": [],
        "mocks": { "rules": null },
    });
    let resp = response(&no_tools.to_string());
    assert_eq!(resp["mock_calls"], json!([]));
    // And with no `mocks` block at all, the field never appears.
    let unmocked = json!({
        "op": "respond",
        "platform": "demo",
        "model": "fake",
        "skill": { "name": "s", "path": "/tmp/s", "instructions": "fake-reply: hi\n" },
        "messages": [],
    });
    let resp = response(&unmocked.to_string());
    assert!(resp.get("mock_calls").is_none());
}

/// A scratch workspace whose `AGENTS.md` carries `script`.
fn workspace(tag: &str, script: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("skilltest-fake-ws-{}-{tag}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("AGENTS.md"), script).unwrap();
    dir
}

fn respond_in(workspace: &std::path::Path, prompt: &str) -> String {
    json!({
        "op": "respond",
        "skill": { "name": "s", "path": "/tmp/s", "instructions": "" },
        "messages": [{ "role": "user", "content": prompt }],
        "workspace": workspace,
    })
    .to_string()
}

#[test]
fn respond_in_a_workspace_reports_the_skills_its_agents_md_scripts() {
    let ws = workspace(
        "select",
        "fake-reply: From the workspace\n\
         <!-- fake-select: book -> scheduler, calendar -->\n\
         <!-- fake-select: hours -> - -->\n\
         <!-- fake-select: silent -> ? -->\n",
    );
    // The first marker whose keyword the prompt carries wins, case-insensitively.
    let resp = response(&respond_in(&ws, "Please BOOK a visit"));
    assert_eq!(resp["message"], "From the workspace");
    assert_eq!(resp["skills_invoked"], json!(["scheduler", "calendar"]));
    // `-` reports that no skill was invoked; so does a prompt no marker matches.
    assert_eq!(
        response(&respond_in(&ws, "opening hours?"))["skills_invoked"],
        json!([])
    );
    assert_eq!(
        response(&respond_in(&ws, "unrelated"))["skills_invoked"],
        json!([])
    );
    // `?` reports nothing at all: the key is absent, as from a harness that
    // does not report invocations.
    assert!(response(&respond_in(&ws, "stay silent"))
        .get("skills_invoked")
        .is_none());
    // Without a workspace the response never carries the key.
    let plain = json!({
        "op": "respond",
        "skill": { "name": "s", "path": "/tmp/s", "instructions": "fake-reply: hi" },
        "messages": [],
    });
    assert!(response(&plain.to_string()).get("skills_invoked").is_none());
}

#[test]
fn respond_in_a_workspace_refuses_a_missing_agents_md_and_a_malformed_marker() {
    let empty =
        std::env::temp_dir().join(format!("skilltest-fake-ws-{}-empty", std::process::id()));
    std::fs::create_dir_all(&empty).unwrap();
    let out = run(&respond_in(&empty, "hi"));
    assert!(!out.status.success());
    assert!(
        String::from_utf8_lossy(&out.stderr).contains("needs an AGENTS.md"),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );

    // No arrow; no keyword (it would match every prompt); a list with an
    // empty name; no skills at all. Each is refused whatever the prompt is.
    for (tag, marker) in [
        ("no-arrow", "fake-select: book scheduler\n"),
        ("no-keyword", "fake-select: -> scheduler\n"),
        ("empty-name", "fake-select: book -> scheduler,, calendar\n"),
        ("no-skills", "fake-select: book ->\n"),
    ] {
        let ws = workspace(tag, marker);
        let out = run(&respond_in(&ws, "something else entirely"));
        assert!(!out.status.success(), "{tag}");
        assert!(
            String::from_utf8_lossy(&out.stderr).contains("fake-select: <keyword> -> <skills>"),
            "{tag} stderr: {}",
            String::from_utf8_lossy(&out.stderr)
        );
    }
}

#[test]
fn respond_in_a_workspace_writes_each_fake_write_file_inside_it_and_refuses_one_outside() {
    let ws = workspace(
        "write",
        "<!-- fake-write: notes.txt booked for tuesday -->\n<!-- fake-reply: ok -->\n",
    );
    let resp = response(&respond_in(&ws, "book a visit"));
    assert_eq!(resp["message"], "ok");
    assert_eq!(
        std::fs::read_to_string(ws.join("notes.txt")).unwrap(),
        "booked for tuesday\n"
    );

    for (tag, marker) in [
        ("write-up", "fake-write: ../escaped.txt x\n"),
        ("write-abs", "fake-write: /tmp/escaped.txt x\n"),
        ("write-none", "fake-write:\n"),
    ] {
        let ws = workspace(tag, marker);
        let out = run(&respond_in(&ws, "hi"));
        assert!(!out.status.success(), "{tag}");
        assert!(
            String::from_utf8_lossy(&out.stderr).contains("fake-write: <relative path> <text>"),
            "{tag} stderr: {}",
            String::from_utf8_lossy(&out.stderr)
        );
    }
}
