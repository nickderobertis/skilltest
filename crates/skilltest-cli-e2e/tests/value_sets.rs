//! Built-CLI journeys for the report's closed value sets: each exposed field
//! serializes only its defined strings, and a value outside its set is refused
//! with an error naming the field at every boundary it can enter through.

mod common;

use std::io::Write as _;
use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::sync::atomic::{AtomicU64, Ordering};

use serde_json::Value;

fn skilltest() -> PathBuf {
    common::built_bin("skilltest")
}

fn fixtures() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../tests/fixtures")
}

/// A unique temp dir for one test's scripted provider.
fn temp_dir(tag: &str) -> PathBuf {
    static N: AtomicU64 = AtomicU64::new(0);
    let dir = std::env::temp_dir().join(format!(
        "skilltest-valuesets-{}-{tag}-{}",
        std::process::id(),
        N.fetch_add(1, Ordering::Relaxed)
    ));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

/// Write an executable shell script into `dir` and return its path.
fn script(dir: &Path, name: &str, body: &str) -> PathBuf {
    let path = dir.join(name);
    let mut f = std::fs::File::create(&path).unwrap();
    f.write_all(format!("#!/bin/sh\n{body}").as_bytes())
        .unwrap();
    let mut perms = std::fs::metadata(&path).unwrap().permissions();
    perms.set_mode(0o755);
    std::fs::set_permissions(&path, perms).unwrap();
    path
}

// llmlint: ignore-block[e2e_not_mocked] A scripted provider speaking the real `CommandProvider` JSON-lines protocol in place of a model: the boundary under test is skilltest's own parsing of a third-party provider's response, which only a provider that answers out of contract can exercise. The `e2e-*` workflows (live/claude, live/harness/<id>) drive real models; see docs/e2e.md.
/// Run the greeter case against a command provider that answers every
/// `respond` with `respond` (one JSON object) and every judge call with a
/// passing verdict.
fn run_with_respond_answer(tag: &str, respond: &Value, extra: &[&str]) -> Output {
    let dir = temp_dir(tag);
    std::fs::write(dir.join("respond.json"), respond.to_string()).unwrap();
    let provider = script(
        &dir,
        "provider",
        &format!(
            "request=$(cat)\ncase \"$request\" in\n\
             *'\"op\":\"respond\"'*) cat '{}' ;;\n\
             *) echo '{{\"value\":true,\"reason\":\"scripted\"}}' ;;\nesac\n",
            dir.join("respond.json").display()
        ),
    );
    Command::new(skilltest())
        .arg("run")
        .arg(fixtures().join("cases/greet_pass.yaml"))
        .arg("--provider")
        .arg(provider)
        .args(["--platform", "demo", "--model", "fake"])
        .args(extra)
        .output()
        .expect("skilltest run executes")
}
// llmlint: ignore-end[e2e_not_mocked]

fn json(output: &Output) -> Value {
    serde_json::from_slice(&output.stdout).expect("stdout is valid JSON")
}

/// The provider error a refused run prints under `--format json`.
fn provider_error(output: &Output) -> String {
    assert_eq!(
        output.status.code(),
        Some(3),
        "stderr: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let err = json(output);
    assert_eq!(err["code"], "provider", "{err}");
    err["message"].as_str().expect("a message").to_string()
}

#[test]
fn tool_event_kinds_serialize_as_their_defined_strings() {
    let respond = serde_json::json!({
        "message": "Hello Dr. Smith",
        "events": [
            { "kind": "tool_call", "name": "bash", "input": { "command": "ls" }, "index": 0 },
            { "kind": "tool_result", "output": "README.md\n", "index": 1 },
        ],
    });
    let out = run_with_respond_answer("kinds", &respond, &["--format", "json"]);
    assert_eq!(
        out.status.code(),
        Some(0),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    let report = json(&out);
    let events = report["runs"][0]["transcript"]["messages"][1]["events"]
        .as_array()
        .expect("the assistant turn carries events");
    let kinds: Vec<&str> = events.iter().map(|e| e["kind"].as_str().unwrap()).collect();
    assert_eq!(kinds, ["tool_call", "tool_result"]);

    // The stream carries the same strings on its `event` lines.
    let out = run_with_respond_answer("kinds-stream", &respond, &["--format", "json-stream"]);
    assert_eq!(out.status.code(), Some(0));
    let stdout = String::from_utf8_lossy(&out.stdout);
    let streamed: Vec<String> = stdout
        .lines()
        .map(|line| serde_json::from_str::<Value>(line).expect("each line is JSON"))
        .filter(|line| line["type"] == "event")
        .map(|line| line["event"]["kind"].as_str().unwrap().to_string())
        .collect();
    assert_eq!(streamed, ["tool_call", "tool_result"]);
}

#[test]
fn a_tool_event_kind_outside_the_set_is_refused_naming_the_field() {
    let respond = serde_json::json!({
        "message": "Hello Dr. Smith",
        "events": [{ "kind": "tool_use", "name": "bash", "index": 0 }],
    });
    let message = provider_error(&run_with_respond_answer(
        "kind-unknown",
        &respond,
        &["--format", "json"],
    ));
    assert!(
        message.contains("tool event field `kind` is `tool_use`")
            && message.contains("tool_call, tool_result"),
        "the refusal names the field, the value and the accepted set: {message}"
    );

    // The streaming run reads the same response and refuses it the same way.
    let out = run_with_respond_answer(
        "kind-unknown-stream",
        &respond,
        &["--format", "json-stream"],
    );
    assert_eq!(out.status.code(), Some(3));
    let stdout = String::from_utf8_lossy(&out.stdout);
    let line: Value = serde_json::from_str(stdout.lines().last().expect("a terminal line"))
        .expect("the terminal line is JSON");
    let message = line["error"]["message"].as_str().unwrap();
    assert!(
        message.contains("tool event field `kind` is `tool_use`"),
        "the streamed refusal names the field: {message}"
    );
}
