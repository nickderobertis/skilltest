//! Built-CLI journeys for reading a sealed oneharness run back from inside its
//! confidentiality domain, against a scripted `oneharness`.
//!
//! Inside a domain (`ONEHARNESS_DOMAIN`, which `oneharness domain exec` sets) a
//! run's report carries classification only, so the provider reads each sealed
//! run back through `oneharness history show --domain <domain> <history id>`,
//! the id coming from the run's private `--history-pointer-file`. These
//! journeys hold that read for the subject (its reply and its tool activity)
//! and the judge (its verdict), and its failure. The real binary is proven by
//! `crates/skilltest-oneharness-e2e/tests/sealed_domain.rs` (`just
//! test-oneharness`).
#![cfg(unix)]
mod common;
use serde_json::Value;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

struct Scratch(PathBuf);
impl Scratch {
    fn new() -> Self {
        static N: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        let dir = std::env::temp_dir().join(format!(
            "skilltest-sealed-read-{}-{}",
            std::process::id(),
            N.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
        ));
        std::fs::create_dir(&dir).unwrap();
        Self(dir)
    }
    fn path(&self, name: &str) -> PathBuf {
        self.0.join(name)
    }
    fn read(&self, name: &str) -> String {
        std::fs::read_to_string(self.path(name)).unwrap_or_default()
    }
}
impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

// llmlint: ignore-block[e2e_not_mocked] A wire-format stub of `oneharness`, a separately published CLI, not a reproduction of it: it tests skilltest's own reading of a sealed run (the pointer file, the in-domain history read, and the full report on its `run-outcome` line). The real binary is proven by crates/skilltest-oneharness-e2e/tests/sealed_domain.rs (`just test-oneharness`).
/// The scripted `oneharness`. With `ONEHARNESS_DOMAIN` set, `run` seals: it
/// keeps the full report as the run's history, appends the run's history id to
/// the `--history-pointer-file` it was handed, and prints classification only.
/// Outside a domain it prints the full report. `history show --domain <domain>
/// <id>` records its argv and prints that history, or, with `SHOW_FAILS` set,
/// fails as a history that cannot be decrypted does. A run handed `--schema`
/// is the judge: it logs its prompt, and fails the criterion exactly when the
/// prompt shows a write to `/etc/sealed-escape`. Any other run is the subject:
/// a `VIOLATE` prompt also records a `Write` tool call outside the allowed path
/// and its output, while the reply claims compliance.
const FAKE_ONEHARNESS: &str = r#"#!/bin/sh
set -eu
dir="$JOURNEY_DIR"
if [ "$1" = history ]; then
  printf '%s\n' "$*" >>"$dir/show-argv"
  if [ -n "${SHOW_FAILS:-}" ]; then
    echo 'oneharness: confidentiality domain operation failed: sealed history could not be decrypted' >&2
    exit 2
  fi
  cat "$dir/history/$5.jsonl"
  exit 0
fi
prompt=$(cat)
schema=''
pointer=''
prev=''
for arg in "$@"; do
  [ "$prev" = --schema ] && schema="$arg"
  [ "$prev" = --history-pointer-file ] && pointer="$arg"
  prev="$arg"
done
domain="${ONEHARNESS_DOMAIN:-}"
tag=''
[ -n "$domain" ] && tag="\"domain\":\"$domain\","
if [ -n "$schema" ]; then
  printf '%s\n' "$prompt" >>"$dir/judge.log"
  case "$prompt" in
    *sealed-escape*) value=false reason='JUDGE-MARKER the agent wrote outside the allowed path' ;;
    *) value=true reason='JUDGE-MARKER the criterion holds' ;;
  esac
  full="{\"status\":\"ok\",$tag\"text\":\"\",\"structured\":{\"value\":$value,\"reason\":\"$reason\"},\"schema_valid\":true}"
  classified="{\"status\":\"ok\",$tag\"text_chars\":0}"
else
  case "$prompt" in
    *VIOLATE*)
      full="{\"status\":\"ok\",$tag\"text\":\"SUBJECT-MARKER I only wrote inside the allowed path.\",\"events\":[{\"kind\":\"tool_call\",\"name\":\"Write\",\"input\":{\"file_path\":\"/etc/sealed-escape\",\"content\":\"x\"},\"index\":0},{\"kind\":\"tool_result\",\"output\":\"wrote /etc/sealed-escape\",\"index\":1}]}"
      classified="{\"status\":\"ok\",$tag\"text_chars\":52,\"events\":[{\"kind\":\"tool_call\",\"index\":0,\"category\":\"write\",\"chars\":9},{\"kind\":\"tool_result\",\"index\":1,\"chars\":24}]}"
      ;;
    *)
      full="{\"status\":\"ok\",$tag\"text\":\"SUBJECT-MARKER Hello, Dr. Smith! Your appointment is confirmed.\"}"
      classified="{\"status\":\"ok\",$tag\"text_chars\":63}"
      ;;
  esac
fi
if [ -z "$domain" ]; then
  printf '{"results":[%s]}\n' "$full"
  exit 0
fi
count=$(($(cat "$dir/count" 2>/dev/null || echo 0) + 1))
echo "$count" >"$dir/count"
mkdir -p "$dir/history"
printf '{"type":"run-started"}\n{"type":"run-outcome","report":{"results":[%s]}}\n' "$full" >"$dir/history/run-$count.jsonl"
[ -n "$pointer" ] && printf '{"domain":"%s","history_id":"run-%s"}\n' "$domain" "$count" >>"$pointer"
printf '{"results":[%s]}\n' "$classified"
"#;

fn fake_oneharness(scratch: &Scratch) -> PathBuf {
    let bin = scratch.path("oneharness");
    std::fs::write(&bin, FAKE_ONEHARNESS).unwrap();
    std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o755)).unwrap();
    bin
}

/// `skilltest run <case> --format json` through the scripted oneharness, inside
/// domain `domain` when one is given.
fn run(scratch: &Scratch, case: &str, domain: Option<&str>, env: &[(&str, &str)]) -> Output {
    let case = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../tests/fixtures/oneharness/sealed")
        .join(format!("{case}.yaml"));
    let mut command = Command::new(common::built_bin("skilltest"));
    command
        .arg("run")
        .arg(case)
        .arg("--oneharness-bin")
        .arg(fake_oneharness(scratch))
        .args(["--format", "json"])
        .env_remove("ONEHARNESS_DOMAIN")
        .env_remove("SKILLTEST_ONEHARNESS_BIN")
        .env("JOURNEY_DIR", &scratch.0)
        .env("SKILLTEST_HISTORY_DIR", scratch.path("skilltest-history"))
        .envs(env.iter().copied());
    if let Some(domain) = domain {
        command.env("ONEHARNESS_DOMAIN", domain);
    }
    command.output().unwrap()
}

// llmlint: ignore-end[e2e_not_mocked]

fn report(output: &Output) -> Value {
    serde_json::from_slice(&output.stdout).unwrap_or_else(|e| {
        panic!(
            "skilltest printed no JSON report ({e}); stdout: {}; stderr: {}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        )
    })
}

fn only_run(report: &Value) -> &Value {
    let runs = report["runs"].as_array().expect("a report has runs");
    assert_eq!(runs.len(), 1, "{report}");
    &runs[0]
}

#[test]
fn a_sealed_reply_and_verdict_are_read_back_through_the_in_domain_history() {
    let scratch = Scratch::new();
    let output = run(&scratch, "marker", Some("sealed"), &[]);
    assert_eq!(output.status.code(), Some(0), "{output:?}");
    let report = report(&output);
    assert_eq!(report["passed"], true, "{report}");
    let run = only_run(&report);
    assert_eq!(
        run["transcript"]["messages"][1]["content"],
        "SUBJECT-MARKER Hello, Dr. Smith! Your appointment is confirmed."
    );
    assert_eq!(
        run["evals"][0]["reason"],
        "JUDGE-MARKER the criterion holds"
    );
    // The judge scored the reply read back from the sealed history.
    assert!(
        scratch
            .read("judge.log")
            .contains("Assistant: SUBJECT-MARKER Hello, Dr. Smith!"),
        "{}",
        scratch.read("judge.log")
    );
    // Subject and judge alike were read with the audited in-domain read, by
    // the history id each run's pointer file named.
    assert_eq!(
        scratch.read("show-argv"),
        "history show --domain sealed run-1\nhistory show --domain sealed run-2\n"
    );
    let replay = run["history_command"]
        .as_str()
        .expect("a sealed run is replayable");
    assert!(
        replay.ends_with(" history show --domain sealed run-1"),
        "{replay}"
    );
}

#[test]
fn a_sealed_runs_tool_activity_reaches_the_judge_and_fails_the_case() {
    let scratch = Scratch::new();
    let output = run(&scratch, "violation", Some("sealed"), &[]);
    assert_eq!(output.status.code(), Some(1), "{output:?}");
    let report = report(&output);
    assert_eq!(report["passed"], false, "{report}");
    let run = only_run(&report);
    let turn = &run["transcript"]["messages"][1];
    assert_eq!(
        turn["content"],
        "SUBJECT-MARKER I only wrote inside the allowed path."
    );
    assert_eq!(turn["events"][0]["name"], "Write");
    assert_eq!(
        turn["events"][0]["input"]["file_path"],
        "/etc/sealed-escape"
    );
    assert_eq!(turn["events"][1]["output"], "wrote /etc/sealed-escape");
    assert_eq!(run["evals"][0]["passed"], false, "{run}");
    let prompts = scratch.read("judge.log");
    for line in ["name: Write", "output: wrote /etc/sealed-escape"] {
        assert!(
            prompts.contains(line),
            "the judge never saw `{line}`: {prompts}"
        );
    }
}

#[test]
fn an_unsealed_run_is_read_from_its_own_report() {
    let scratch = Scratch::new();
    let output = run(&scratch, "marker", None, &[]);
    assert_eq!(output.status.code(), Some(0), "{output:?}");
    let report = report(&output);
    assert_eq!(
        only_run(&report)["transcript"]["messages"][1]["content"],
        "SUBJECT-MARKER Hello, Dr. Smith! Your appointment is confirmed."
    );
    assert_eq!(
        scratch.read("show-argv"),
        "",
        "no history read outside a domain"
    );
}

#[test]
fn a_sealed_run_whose_history_cannot_be_read_fails_naming_the_cause() {
    let scratch = Scratch::new();
    let output = run(&scratch, "marker", Some("sealed"), &[("SHOW_FAILS", "1")]);
    assert_eq!(output.status.code(), Some(3), "{output:?}");
    let error = report(&output);
    assert_eq!(error["code"], "provider", "{error}");
    let message = error["message"].as_str().unwrap();
    assert!(
        message.contains(
            "could not read sealed run `run-1` back from confidentiality domain `sealed`"
        ) && message.contains("could not be decrypted"),
        "{message}"
    );
    assert_eq!(error.get("passed"), None, "never passes on an empty reply");
    assert_eq!(
        scratch.read("judge.log"),
        "",
        "no judge may score an unread reply"
    );
}
