//! The live suite's case files, through the **built** CLI with only the paid
//! harness doubled.
//!
//! `live/claude` runs these same files against a real model, where a criterion
//! that leaves room for a strict reading fails the run some of the time. Each
//! test here replays one such reading deterministically, so the wording that
//! closed it cannot drift back.

#![cfg(unix)]

mod common;

use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};
use std::process::Command;

use serde_json::Value;

/// A directory of this test's own, so tests sharing a process never share a file.
fn scratch(tag: &str) -> PathBuf {
    let dir =
        std::env::temp_dir().join(format!("skilltest-live-cases-{}-{tag}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn live_case(name: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../tests/fixtures/live/cases")
        .join(name)
}

// llmlint: ignore-block[e2e_not_mocked] The double stands in for the paid harness and judge model only — the one thing a deterministic gate cannot call. The case file, its skill and the CLI's run loop are the real ones, and the real model runs this file in live/claude (`just test-live`).
/// A command provider standing in for the harness: the `echo-ok` skill's reply,
/// the persona's reply, and the strict judge CI's `live-claude` job met, which
/// read a bare "ok" as no reply at all. It accepts the one-word turn only when
/// the criterion itself says that word counts.
fn strict_judge_provider(scratch: &Path) -> PathBuf {
    let path = scratch.join("provider.sh");
    std::fs::write(
        &path,
        r#"#!/bin/sh
request="$(cat)"
case "$request" in
  *'"op":"respond"'*) echo '{"message":"ok","done":false}' ;;
  *'"op":"user"'*) echo '{"message":"continue","stop":false}' ;;
  *'"op":"judge"'*)
    case "$request" in
      *'\"ok\"'*) echo '{"value":true,"reason":"each user message got the reply the criterion names"}' ;;
      *) echo '{"value":false,"reason":"the turns consist only of the bare word ok, which does not constitute a reply"}' ;;
    esac ;;
  *) echo "unexpected request: $request" >&2; exit 2 ;;
esac
"#,
    )
    .unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    path
}
// llmlint: ignore-end[e2e_not_mocked]

#[test]
fn multi_turn_criterion_survives_a_judge_that_discounts_one_word_replies() {
    let provider = strict_judge_provider(&scratch("committed"));
    let out = Command::new(common::built_bin("skilltest"))
        .arg("run")
        .arg(live_case("multiturn.yaml"))
        .args(["--provider", &provider.to_string_lossy()])
        .args(["--platform", "demo", "--model", "fake", "--format", "json"])
        .output()
        .expect("the built CLI runs");
    let report: Value = serde_json::from_slice(&out.stdout).unwrap_or_else(|e| {
        panic!(
            "stdout is not a JSON report ({e}); stderr: {}",
            String::from_utf8_lossy(&out.stderr)
        )
    });
    let run = &report["runs"][0];

    assert_eq!(run["turns"], 2, "report: {report:#}");
    assert_eq!(
        run["evals"][0]["label"], "assistant-responded",
        "report: {report:#}"
    );
    assert_eq!(
        report["passed"],
        Value::Bool(true),
        "the criterion must tell the judge the skill's one-word reply counts; report: {report:#}"
    );
    assert_eq!(out.status.code(), Some(0));
}

#[test]
fn a_criterion_that_does_not_name_the_reply_fails_under_the_same_judge() {
    // The recovery path's other half: the wording CI failed on still fails here,
    // so the test above is deciding on the criterion and not on the double.
    let dir = scratch("unnamed-reply");
    let provider = strict_judge_provider(&dir);
    let case = dir.join("multiturn.yaml");
    let skill = live_case("../skills/echo-ok");
    std::fs::write(
        &case,
        format!(
            "name: live_multiturn\nskill: {}\ninput: \"hello\"\nuser:\n  persona: \"Reply with: continue\"\n  max_turns: 2\nevals:\n  - type: boolean\n    name: assistant-responded\n    criterion: \"the assistant produced a reply to the user on each of its turns\"\n",
            skill.display()
        ),
    )
    .unwrap();

    let out = Command::new(common::built_bin("skilltest"))
        .arg("run")
        .arg(&case)
        .args(["--provider", &provider.to_string_lossy()])
        .args(["--platform", "demo", "--model", "fake", "--format", "json"])
        .output()
        .expect("the built CLI runs");
    let report: Value = serde_json::from_slice(&out.stdout).expect("a JSON report");

    assert_eq!(out.status.code(), Some(1), "report: {report:#}");
    assert_eq!(report["passed"], Value::Bool(false));
    assert!(
        report["runs"][0]["evals"][0]["reason"]
            .as_str()
            .is_some_and(|reason| reason.contains("does not constitute a reply")),
        "report: {report:#}"
    );
}
