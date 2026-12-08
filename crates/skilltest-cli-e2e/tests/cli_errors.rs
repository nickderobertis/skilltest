//! End-to-end coverage of the CLI's error-classification and dispatch paths,
//! driving the **built** `skilltest` binary the way users do — as a subprocess.
//!
//! These complement `e2e.rs` (the happy/representative journeys) by exercising
//! the provider-error hint branches (`report_error`), the explicit `--config`
//! path, the validate JSON/human surfaces, and the API-judge wiring — all
//! offline, against deterministic fake `oneharness` / provider scripts.

#![cfg(unix)]

mod common;

use std::io::Write as _;
use std::os::unix::fs::PermissionsExt as _;
use std::path::PathBuf;
use std::process::{Command, Output};
use std::sync::atomic::{AtomicU64, Ordering};

use serde_json::Value;

fn skilltest() -> PathBuf {
    common::built_bin("skilltest")
}

fn fake_provider() -> PathBuf {
    common::built_bin("skilltest-fake-provider")
}

fn fixtures() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../tests/fixtures")
}

/// A unique temp dir for one test artifact set.
fn temp_dir(tag: &str) -> PathBuf {
    static N: AtomicU64 = AtomicU64::new(0);
    let dir = std::env::temp_dir().join(format!(
        "skilltest-clierr-{}-{tag}-{}",
        std::process::id(),
        N.fetch_add(1, Ordering::Relaxed)
    ));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

/// Write an executable shell script into `dir` and return its path.
fn script(dir: &std::path::Path, name: &str, body: &str) -> PathBuf {
    let path = dir.join(name);
    let mut f = std::fs::File::create(&path).unwrap();
    f.write_all(format!("#!/bin/sh\n{body}").as_bytes())
        .unwrap();
    let mut perms = std::fs::metadata(&path).unwrap().permissions();
    perms.set_mode(0o755);
    std::fs::set_permissions(&path, perms).unwrap();
    path
}

// llmlint: ignore-block[e2e_not_mocked] A wire-format stub of `oneharness`, a separately published CLI, not a reproduction of it: it tests skilltest's own handling of its output (each classified `failure_kind`). The real binary is proven by crates/skilltest-oneharness-e2e/tests/oneharness_integration.rs (`just test-oneharness`, e2e-claude.yml) and ci.yml's `live-*` jobs.
/// A fake `oneharness` that emits a single result with the given `failure_kind`,
/// so the CLI's classified-error hint for that kind is exercised end to end.
fn fake_oneharness(dir: &std::path::Path, failure_kind: &str) -> PathBuf {
    script(
        dir,
        "oneharness",
        &format!(
            "cat >/dev/null\necho '{{\"results\":[{{\"status\":\"nonzero\",\
             \"failure_kind\":\"{failure_kind}\",\"error\":\"simulated {failure_kind}\"}}]}}'\n"
        ),
    )
}
// llmlint: ignore-end[e2e_not_mocked]

// llmlint: ignore-block[e2e_not_mocked] A wire-format stub of `oneharness`, a separately published CLI, not a reproduction of it: it tests skilltest's own handling of its output (a failed `--stream` result). The real binary is proven by crates/skilltest-oneharness-e2e/tests/oneharness_integration.rs (`just test-oneharness`, e2e-claude.yml) and ci.yml's `live-*` jobs.
/// A fake `oneharness` speaking the `run --stream` NDJSON protocol: a single
/// terminal `{"type":"result","report":{…}}` line whose result has the given
/// `status` (no `failure_kind`), so the streaming pipeline's failure path is
/// exercised end to end.
fn fake_oneharness_stream(dir: &std::path::Path, status: &str) -> PathBuf {
    script(
        dir,
        "oneharness",
        &format!(
            "cat >/dev/null\nprintf '%s\\n' '{{\"type\":\"result\",\"report\":\
             {{\"results\":[{{\"status\":\"{status}\",\"stderr\":\"simulated {status}\"}}]}}}}'\n"
        ),
    )
}
// llmlint: ignore-end[e2e_not_mocked]

// llmlint: ignore-block[e2e_not_mocked] Fakes only the paid model boundary: `skilltest-fake-provider` speaks the real `CommandProvider` protocol in place of a model. ci.yml's `live-*` jobs (live/claude, live/harness/<id>) drive the real one; see docs/e2e.md.
fn run_passing_case(extra: &[&str]) -> Output {
    let mut cmd = Command::new(skilltest());
    cmd.arg("run")
        .arg(fixtures().join("cases/greet_pass.yaml"))
        .arg("--provider")
        .arg(fake_provider())
        .args(["--platform", "demo", "--model", "fake"])
        .args(extra);
    cmd.output().expect("skilltest run executes")
}
// llmlint: ignore-end[e2e_not_mocked]

#[test]
fn classified_provider_errors_print_their_hint() {
    // Each failure_kind the harness can report maps to a distinct, pointed hint
    // and always exits with the provider-error code (3).
    let cases = [
        ("auth", "credentials"),
        ("rate_limit", "rate-limited"),
        ("model_not_found", "does not recognize this model"),
        ("quota", "quota"),
        ("overloaded", "overloaded"),
        ("timeout", "timed out"),
        ("spawn", "could not start the provider"),
        ("protocol", "violated the protocol"),
        ("some_other_kind", "see provider docs"),
    ];
    for (kind, needle) in cases {
        let dir = temp_dir(kind);
        let oh = fake_oneharness(&dir, kind);
        let out = Command::new(skilltest())
            .arg("run")
            .arg(fixtures().join("cases/greet_pass.yaml"))
            .args(["--oneharness-bin", oh.to_str().unwrap()])
            .args(["--platform", "claude-code", "--model", "sonnet"])
            .output()
            .expect("executes");
        assert_eq!(
            out.status.code(),
            Some(3),
            "{kind} should exit 3, stderr: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert!(
            stderr.contains(needle),
            "{kind} hint should mention {needle:?}, got: {stderr}"
        );
    }
}

#[test]
fn json_format_provider_error_emits_structured_error() {
    // On `--format json`, a provider failure emits the structured error on stdout
    // (carrying the classified `kind`/`context`) while the human hint still goes
    // to stderr — so an SDK consumer branches on `kind`, not the message string.
    let dir = temp_dir("json-provider-err");
    let oh = fake_oneharness(&dir, "auth");
    let out = Command::new(skilltest())
        .arg("run")
        .arg(fixtures().join("cases/greet_pass.yaml"))
        .args(["--oneharness-bin", oh.to_str().unwrap()])
        .args(["--platform", "claude-code", "--model", "sonnet"])
        .args(["--format", "json"])
        .output()
        .expect("executes");
    assert_eq!(out.status.code(), Some(3));
    let err: Value = serde_json::from_slice(&out.stdout).expect("stdout is the JSON error");
    assert_eq!(err["code"], "provider");
    assert_eq!(err["kind"], "auth");
    assert_eq!(err["context"], "oneharness:claude-code");
    assert!(
        err["message"]
            .as_str()
            .unwrap()
            .contains("harness run failed"),
        "message: {err}"
    );
    assert!(
        String::from_utf8_lossy(&out.stderr).contains("credentials"),
        "human hint still on stderr"
    );
}

#[test]
fn json_format_classifies_a_timeout_status() {
    // oneharness reports a deadline as `status: "timeout"` with no `failure_kind`.
    // skilltest still classifies it, so the JSON error carries `kind: "timeout"`
    // — the case that motivated structured errors (no message-string parsing).
    let dir = temp_dir("json-timeout");
    let oh = script(
        &dir,
        "oneharness",
        "cat >/dev/null\necho '{\"results\":[{\"status\":\"timeout\",\
         \"stderr\":\"deadline exceeded\"}]}'\n",
    );
    let out = Command::new(skilltest())
        .arg("run")
        .arg(fixtures().join("cases/greet_pass.yaml"))
        .args(["--oneharness-bin", oh.to_str().unwrap()])
        .args(["--platform", "claude-code", "--model", "sonnet"])
        .args(["--format", "json"])
        .output()
        .expect("executes");
    assert_eq!(out.status.code(), Some(3));
    let err: Value = serde_json::from_slice(&out.stdout).expect("stdout is the JSON error");
    assert_eq!(err["kind"], "timeout");
    assert!(
        String::from_utf8_lossy(&out.stderr).contains("timed out"),
        "timeout hint on stderr"
    );
}

#[test]
fn json_format_usage_error_emits_structured_error_without_kind() {
    // A usage error (exit 2) is emitted in JSON mode too, as `code: "usage"` with
    // no provider `kind`/`context`.
    let dir = temp_dir("json-usage-err");
    let bad = dir.join("bad.yaml");
    std::fs::write(&bad, "input: [unterminated\n").unwrap();
    let out = Command::new(skilltest())
        .arg("run")
        .arg(&bad)
        .arg("--provider")
        .arg(fake_provider())
        .args(["--platform", "demo", "--model", "fake", "--format", "json"])
        .output()
        .expect("executes");
    assert_eq!(out.status.code(), Some(2));
    let err: Value = serde_json::from_slice(&out.stdout).expect("stdout is the JSON error");
    assert_eq!(err["code"], "usage");
    assert!(err["kind"].is_null(), "usage errors carry no kind: {err}");
    assert!(err["context"].is_null());
}

#[test]
fn json_stream_error_emits_a_terminal_error_line() {
    // On `--format json-stream`, a failure is the terminal `{"type":"error",…}`
    // NDJSON line, so the streaming SDK reads the same structured error.
    let dir = temp_dir("json-stream-err");
    let bad = dir.join("bad.yaml");
    std::fs::write(&bad, "input: [unterminated\n").unwrap();
    let out = Command::new(skilltest())
        .arg("run")
        .arg(&bad)
        .arg("--provider")
        .arg(fake_provider())
        .args([
            "--platform",
            "demo",
            "--model",
            "fake",
            "--format",
            "json-stream",
        ])
        .output()
        .expect("executes");
    assert_eq!(out.status.code(), Some(2));
    let stdout = String::from_utf8_lossy(&out.stdout);
    let line = stdout.lines().last().expect("a terminal NDJSON line");
    let obj: Value = serde_json::from_str(line).expect("the terminal line is JSON");
    assert_eq!(obj["type"], "error");
    assert_eq!(obj["error"]["code"], "usage");
}

#[test]
fn json_stream_provider_error_emits_a_classified_terminal_line() {
    // A provider failure *during* a streamed run (not a pre-stream usage error)
    // is emitted as the terminal `{"type":"error",…}` line, classified — so the
    // streaming SDK path surfaces the same typed error as the buffered one.
    let dir = temp_dir("json-stream-provider");
    let oh = fake_oneharness_stream(&dir, "timeout");
    let out = Command::new(skilltest())
        .arg("run")
        .arg(fixtures().join("cases/greet_pass.yaml"))
        .args(["--oneharness-bin", oh.to_str().unwrap()])
        .args(["--platform", "claude-code", "--model", "sonnet"])
        .args(["--format", "json-stream"])
        .output()
        .expect("executes");
    assert_eq!(out.status.code(), Some(3));
    let stdout = String::from_utf8_lossy(&out.stdout);
    let line = stdout.lines().last().expect("a terminal NDJSON line");
    let obj: Value = serde_json::from_str(line).expect("the terminal line is JSON");
    assert_eq!(obj["type"], "error");
    assert_eq!(obj["error"]["code"], "provider");
    assert_eq!(obj["error"]["kind"], "timeout");
}

// llmlint: ignore-block[e2e_not_mocked] A replay of `oneharness`, a separately published CLI, not a reproduction of it: each skill turn is a result the real binary wrote (tests/fixtures/oneharness/results), so the subject is skilltest's own reading of that output. The real binary is proven by crates/skilltest-oneharness-e2e/tests/oneharness_integration.rs (`just test-oneharness`, e2e-claude.yml) and ci.yml's `live-*` jobs.
/// Run the greeter case against an `oneharness` that answers the skill turn
/// with `report` (a whole run report) and exits `exit`, and any judge call
/// with a passing verdict.
fn run_against_recorded_result(tag: &str, report: &str, exit: i32) -> Output {
    let dir = temp_dir(tag);
    std::fs::write(dir.join("report.json"), report).unwrap();
    let oh = script(
        &dir,
        "oneharness",
        &format!(
            "judge=''\nfor arg in \"$@\"; do [ \"$arg\" = --schema ] && judge=1; done\n\
             cat >/dev/null\n\
             if [ -n \"$judge\" ]; then\n\
             echo '{{\"results\":[{{\"status\":\"ok\",\"structured\":\
             {{\"value\":true,\"reason\":\"recorded\"}},\"schema_valid\":true}}]}}'\n\
             exit 0\nfi\n\
             cat '{}'\nexit {exit}\n",
            dir.join("report.json").display()
        ),
    );
    Command::new(skilltest())
        .arg("run")
        .arg(fixtures().join("cases/greet_pass.yaml"))
        .args(["--oneharness-bin", oh.to_str().unwrap()])
        .args(["--platform", "claude-code", "--model", "sonnet"])
        .args(["--format", "json"])
        .output()
        .expect("executes")
}
// llmlint: ignore-end[e2e_not_mocked]

fn recorded_result(status: &str) -> String {
    std::fs::read_to_string(fixtures().join(format!("oneharness/results/{status}.json")))
        .expect("a recorded oneharness result")
}

#[test]
fn every_status_oneharness_reports_is_accepted() {
    // `ok` is a scored run; every other status is the provider error it always
    // was, read from the result rather than refused as unparseable.
    let out = run_against_recorded_result("status-ok", &recorded_result("ok"), 0);
    assert_eq!(
        out.status.code(),
        Some(0),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    let report: Value = serde_json::from_slice(&out.stdout).expect("stdout is the report");
    assert_eq!(report["passed"], true);

    for (status, exit, kind) in [
        ("nonzero", 1, Value::Null),
        ("timeout", 1, Value::from("timeout")),
        ("cancelled", 1, Value::Null),
        ("spawn-error", 1, Value::Null),
        ("skipped", 1, Value::Null),
        ("planned", 0, Value::Null),
    ] {
        let out = run_against_recorded_result(status, &recorded_result(status), exit);
        assert_eq!(out.status.code(), Some(3), "{status}");
        let err: Value = serde_json::from_slice(&out.stdout).expect("stdout is the JSON error");
        assert_eq!(err["code"], "provider", "{status}: {err}");
        assert_eq!(err["kind"], kind, "{status}: {err}");
        let message = err["message"].as_str().unwrap();
        assert!(
            !message.contains("could not parse oneharness output"),
            "{status} was refused instead of read: {message}"
        );
    }
}

#[test]
fn a_status_oneharness_does_not_report_is_refused_naming_the_field() {
    let report = recorded_result("ok").replace(r#""status": "ok""#, r#""status": "exploded""#);
    assert!(
        report.contains("exploded"),
        "the recorded status was edited"
    );

    let out = run_against_recorded_result("status-unknown", &report, 0);
    assert_eq!(out.status.code(), Some(3));
    let err: Value = serde_json::from_slice(&out.stdout).expect("stdout is the JSON error");
    let message = err["message"].as_str().unwrap();
    assert!(
        message.contains("could not parse oneharness output")
            && message.contains("result field `status` is `exploded`")
            && message.contains("spawn-error"),
        "the refusal names the field, the value and the accepted set: {message}"
    );

    // The streaming path reads the same report from its terminal line.
    let dir = temp_dir("status-unknown-stream");
    let oh = fake_oneharness_stream(&dir, "exploded");
    let out = Command::new(skilltest())
        .arg("run")
        .arg(fixtures().join("cases/greet_pass.yaml"))
        .args(["--oneharness-bin", oh.to_str().unwrap()])
        .args(["--platform", "claude-code", "--model", "sonnet"])
        .args(["--format", "json-stream"])
        .output()
        .expect("executes");
    assert_eq!(out.status.code(), Some(3));
    let stdout = String::from_utf8_lossy(&out.stdout);
    let line: Value = serde_json::from_str(stdout.lines().last().expect("a terminal line"))
        .expect("the terminal line is JSON");
    let message = line["error"]["message"].as_str().unwrap();
    assert!(
        message.contains("result field `status` is `exploded`"),
        "the streamed refusal names the field: {message}"
    );
}

#[test]
fn unclassified_provider_error_prints_generic_hint() {
    // A provider command that cannot even start yields an *unclassified*
    // provider error, which prints the generic "install / pass --provider" hint.
    let out = Command::new(skilltest())
        .arg("run")
        .arg(fixtures().join("cases/greet_pass.yaml"))
        .args(["--provider", "/nonexistent/skilltest-provider"])
        .args(["--platform", "demo", "--model", "fake"])
        .output()
        .expect("executes");
    assert_eq!(out.status.code(), Some(3));
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(stderr.contains("on PATH"), "generic hint: {stderr}");
}

#[test]
fn explicit_config_flag_is_loaded() {
    let dir = temp_dir("config");
    let cfg = dir.join("custom.yaml");
    std::fs::write(
        &cfg,
        format!(
            "provider:\n  kind: command\n  command: [\"{}\"]\nplatforms: [demo]\nmodels: [fake]\n",
            fake_provider().display()
        ),
    )
    .unwrap();
    let out = Command::new(skilltest())
        .args(["--config", cfg.to_str().unwrap()])
        .arg("run")
        .arg(fixtures().join("cases/greet_pass.yaml"))
        .args(["--format", "json"])
        .output()
        .expect("executes");
    assert!(
        out.status.success(),
        "explicit config run passes: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    let report: Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(report["passed"], Value::Bool(true));
}

#[test]
fn explicit_config_missing_file_exits_two() {
    let out = Command::new(skilltest())
        .args(["--config", "/no/such/skilltest-config.yaml"])
        .arg("run")
        .arg(fixtures().join("cases/greet_pass.yaml"))
        .output()
        .expect("executes");
    assert_eq!(
        out.status.code(),
        Some(2),
        "missing config is a usage error"
    );
}

#[test]
fn run_human_format_prints_a_summary() {
    let out = run_passing_case(&[]);
    assert!(out.status.success());
    let stdout = String::from_utf8_lossy(&out.stdout);
    assert!(stdout.contains("PASS"), "human summary: {stdout}");
    assert!(stdout.contains("runs passed"), "tally: {stdout}");
}

#[test]
fn validate_json_format_reports_findings() {
    let out = Command::new(skilltest())
        .arg("validate")
        .arg(fixtures().join("skills/invalid"))
        .args(["--format", "json"])
        .output()
        .expect("executes");
    // An invalid skill exits 1 even in JSON mode.
    assert_eq!(out.status.code(), Some(1));
    let report: Value = serde_json::from_slice(&out.stdout).expect("valid JSON");
    assert_eq!(report["valid"], Value::Bool(false));
    assert!(!report["findings"].as_array().unwrap().is_empty());
}

#[test]
fn validate_json_format_on_a_good_skill_is_valid() {
    let out = Command::new(skilltest())
        .arg("validate")
        .arg(fixtures().join("skills/greeter"))
        .args(["--format", "json"])
        .output()
        .expect("executes");
    assert!(out.status.success());
    let report: Value = serde_json::from_slice(&out.stdout).expect("valid JSON");
    assert_eq!(report["valid"], Value::Bool(true));
}

#[test]
fn init_into_a_path_under_a_file_is_an_io_error() {
    // Point `init` at a directory whose parent is actually a regular file, so
    // scaffolding's `create_dir_all` fails — exercising the IO error path.
    let dir = temp_dir("init-io");
    let blocker = dir.join("blocker");
    std::fs::write(&blocker, "i am a file, not a dir").unwrap();
    let target = blocker.join("nested");
    let out = Command::new(skilltest())
        .arg("init")
        .arg(&target)
        .output()
        .expect("executes");
    assert_eq!(out.status.code(), Some(2), "io failure is a usage error");
}

#[test]
fn api_judge_without_key_is_a_classified_auth_error() {
    // Wire the API judge (SplitProvider): the skill runs through the fake
    // command provider, but judging goes to the API judge, which fails with a
    // classified `auth` error when its key env var is unset — exercising the
    // build_provider API-split path and the auth hint, end to end.
    let dir = temp_dir("apijudge");
    let cfg = dir.join("skilltest.yaml");
    std::fs::write(
        &cfg,
        format!(
            "provider:\n  kind: command\n  command: [\"{}\"]\n\
             platforms: [demo]\nmodels: [fake]\n\
             judge:\n  kind: api\n  vendor: anthropic\n  api_key_env: SKILLTEST_DEFINITELY_UNSET\n",
            fake_provider().display()
        ),
    )
    .unwrap();
    let out = Command::new(skilltest())
        .args(["--config", cfg.to_str().unwrap()])
        .arg("run")
        .arg(fixtures().join("cases/greet_pass.yaml"))
        .env_remove("SKILLTEST_DEFINITELY_UNSET")
        .output()
        .expect("executes");
    assert_eq!(
        out.status.code(),
        Some(3),
        "missing API key is a provider error, stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(stderr.contains("credentials"), "auth hint: {stderr}");
}

// llmlint: ignore-block[e2e_not_mocked] Doubles only the vendor's HTTP response: `curl` is the API judge's transport and the paid API behind it cannot be called in the gate. The config's `curl_bin` points the built CLI at a script printing an Anthropic-shaped body; live/judge-api (`just test-judge-api`) drives the real API.
/// Run the greeter case with the API judge reading `body` as Anthropic's reply.
fn run_with_anthropic_reply(tag: &str, body: &str) -> Output {
    let dir = temp_dir(tag);
    std::fs::write(dir.join("body.json"), body).unwrap();
    let curl = script(
        &dir,
        "curl",
        &format!(
            "cat >/dev/null\ncat '{}'\n",
            dir.join("body.json").display()
        ),
    );
    let cfg = dir.join("skilltest.yaml");
    std::fs::write(
        &cfg,
        format!(
            "provider:\n  kind: command\n  command: [\"{}\"]\n\
             platforms: [demo]\nmodels: [fake]\n\
             judge:\n  kind: api\n  vendor: anthropic\n  api_key_env: SKILLTEST_E2E_API_KEY\n  \
             curl_bin: \"{}\"\n",
            fake_provider().display(),
            curl.display()
        ),
    )
    .unwrap();
    Command::new(skilltest())
        .args(["--config", cfg.to_str().unwrap()])
        .arg("run")
        .arg(fixtures().join("cases/greet_pass.yaml"))
        .args(["--format", "json"])
        .env("SKILLTEST_E2E_API_KEY", "sk-not-a-real-key")
        .output()
        .expect("executes")
}
// llmlint: ignore-end[e2e_not_mocked]

#[test]
fn api_judge_reads_text_blocks_and_refuses_one_without_text() {
    // A reply's verdict is its text blocks; other block types are read past.
    let out = run_with_anthropic_reply(
        "anthropic-ok",
        r#"{"content":[{"type":"thinking","thinking":"hm"},{"type":"text","text":"{\"value\": true, \"reason\": \"greets\"}"}],"stop_reason":"end_turn"}"#,
    );
    assert_eq!(
        out.status.code(),
        Some(0),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    let report: Value = serde_json::from_slice(&out.stdout).expect("stdout is the report");
    assert_eq!(report["runs"][0]["evals"][0]["reason"], "greets");

    // A text block with no text is a malformed reply, named as such — not a
    // reply that merely said nothing.
    let out = run_with_anthropic_reply(
        "anthropic-textless",
        r#"{"content":[{"type":"text"}],"stop_reason":"end_turn"}"#,
    );
    assert_eq!(out.status.code(), Some(3));
    let err: Value = serde_json::from_slice(&out.stdout).expect("stdout is the JSON error");
    let message = err["message"].as_str().unwrap();
    assert!(
        message.contains("could not parse API response") && message.contains("`text`"),
        "the refusal names the missing field: {message}"
    );
}

// llmlint: ignore-block[e2e_not_mocked] A wire-format stub of `oneharness`, a separately published CLI, not a reproduction of it: it tests skilltest's own reading of the spy log oneharness appends to `--spy-file`. The real hook and log are proven by crates/skilltest-oneharness-e2e/tests/oneharness_integration.rs (`just test-oneharness`, e2e-claude.yml) and ci.yml's `live-*` jobs.
/// Run a spied case against an `oneharness` that logs one tool call with the
/// given verdict to its `--spy-file`.
fn run_with_spy_log_verdict(action: &str) -> Output {
    let dir = temp_dir(&format!("spy-{action}"));
    let oh = script(
        &dir,
        "oneharness",
        &format!(
            "spy=''\njudge=''\nwhile [ \"$#\" -gt 0 ]; do\n\
             case \"$1\" in --spy-file) spy=\"$2\" ;; --schema) judge=1 ;; esac\nshift\ndone\n\
             cat >/dev/null\n\
             if [ -n \"$judge\" ]; then\n\
             echo '{{\"results\":[{{\"status\":\"ok\",\"structured\":\
             {{\"value\":true,\"reason\":\"ok\"}},\"schema_valid\":true}}]}}'\n\
             exit 0\nfi\n\
             if [ -n \"$spy\" ]; then\n\
             echo '{{\"event\":{{\"tool_name\":\"Bash\",\"tool_input\":{{\"command\":\"ls\"}}}},\
             \"action\":\"{action}\",\"rule\":null}}' >>\"$spy\" || exit 9\nfi\n\
             echo '{{\"results\":[{{\"status\":\"ok\",\"text\":\"Hello Dr. Smith\"}}]}}'\n"
        ),
    );
    Command::new(skilltest())
        .arg("run")
        .arg(fixtures().join("cases/greet_pass.yaml"))
        .args(["--oneharness-bin", oh.to_str().unwrap()])
        .args(["--platform", "claude-code", "--model", "sonnet"])
        .args(["--spy", "--format", "json"])
        .output()
        .expect("executes")
}
// llmlint: ignore-end[e2e_not_mocked]

#[test]
fn a_spy_log_verdict_oneharness_does_not_write_is_refused() {
    let out = run_with_spy_log_verdict("allow");
    assert_eq!(
        out.status.code(),
        Some(0),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    let report: Value = serde_json::from_slice(&out.stdout).expect("stdout is the report");
    assert_eq!(report["runs"][0]["mock_calls"][0]["action"], "allow");

    let out = run_with_spy_log_verdict("exploded");
    assert_eq!(out.status.code(), Some(3));
    let err: Value = serde_json::from_slice(&out.stdout).expect("stdout is the JSON error");
    let message = err["message"].as_str().unwrap();
    assert!(
        message.contains("invalid spy-log line") && message.contains("exploded"),
        "the refusal quotes the line: {message}"
    );
}

#[test]
fn yaml_input_errors_name_the_file_and_problem() {
    let dir = temp_dir("yaml-inputs");
    for (source, text, problem) in [
        ("config", "platfoms: [demo]\n", "platfoms"),
        (
            "case",
            "skill: ./x\ninput: hi\nevals: [{type: boolean, criterion: c, expcted: false}]\n",
            "expcted",
        ),
        ("mocks", "- match: {tool: bash}\n  stubb: x\n", "stubb"),
        ("config", "spy: no\n", "invalid boolean"),
        (
            "case",
            "skill: ./x\ninput: hi\nspy: no\nevals: [{type: boolean, criterion: c}]\n",
            "invalid boolean",
        ),
        ("config", "<<: {}\n", "merge"),
        ("case", "<<: {}\n", "merge"),
        ("mocks", "- <<: {}\n", "merge"),
        ("config", "[", "line"),
        ("case", "[", "line"),
        ("mocks", "[", "line"),
    ] {
        let path = dir.join(format!("{source}.yaml"));
        std::fs::write(&path, text).unwrap();
        let mut cmd = Command::new(skilltest());
        if source == "config" {
            cmd.arg("--config").arg(&path);
        }
        cmd.arg("run");
        if source == "case" {
            cmd.arg(&path);
        } else {
            cmd.arg(fixtures().join("cases/greet_pass.yaml"));
        }
        if source == "mocks" {
            cmd.arg("--mocks").arg(&path);
        }
        let out = cmd.args(["--format", "json"]).output().unwrap();
        assert_eq!(out.status.code(), Some(2), "{source}: {out:?}");
        let error: Value = serde_json::from_slice(&out.stdout).unwrap();
        assert_eq!(error["code"], "usage");
        let message = error["message"].as_str().unwrap();
        assert!(message.contains(path.to_str().unwrap()), "{message}");
        assert!(message.contains(problem), "{message}");
        assert!(!message.contains('\n'), "snippet suppressed: {message}");
        if problem == "line" {
            assert!(message.contains("column"), "{message}");
        } else if !matches!(problem, "invalid boolean" | "merge") {
            assert!(message.contains("unknown field"), "{message}");
        } else {
            assert!(
                message.contains("line") && message.contains("column"),
                "{message}"
            );
        }
    }
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn yaml_no_remains_text_in_mock_actions_through_each_loader() {
    let dir = temp_dir("strict-booleans");
    let mocks = "- match: {tool: bash}\n  deny: no\n";
    let config = dir.join("skilltest.yaml");
    std::fs::write(
        &config,
        format!(
            "mocks:\n{}",
            mocks
                .lines()
                .map(|line| format!("  {line}\n"))
                .collect::<String>()
        ),
    )
    .unwrap();
    let case = dir.join("case.yaml");
    std::fs::write(
        &case,
        format!(
            "skill: {}\ninput: hi\nevals: [{{type: boolean, criterion: '`Hello`'}}]\nmocks:\n{}",
            fixtures().join("skills/greeter").display(),
            mocks
                .lines()
                .map(|line| format!("  {line}\n"))
                .collect::<String>()
        ),
    )
    .unwrap();
    let mocks_file = dir.join("mocks.yaml");
    std::fs::write(&mocks_file, mocks).unwrap();
    for source in ["config", "case", "mocks"] {
        let mut cmd = Command::new(skilltest());
        if source == "config" {
            cmd.arg("--config").arg(&config);
        }
        cmd.arg("run").arg(if source == "case" {
            case.clone()
        } else {
            fixtures().join("cases/greet_pass.yaml")
        });
        if source == "mocks" {
            cmd.arg("--mocks").arg(&mocks_file);
        }
        let out = cmd
            .arg("--provider")
            .arg(fake_provider())
            .args(["--platform", "demo", "--model", "fake", "--format", "json"])
            .output()
            .unwrap();
        assert_eq!(
            out.status.code(),
            Some(0),
            "{source}: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        let report: Value = serde_json::from_slice(&out.stdout).unwrap();
        assert_eq!(report["summary"]["failed"], 0, "{report}");
    }
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn skill_frontmatter_uses_the_same_yaml_policies() {
    let dir = temp_dir("frontmatter-policies");
    let skill = dir.join("no");
    std::fs::create_dir(&skill).unwrap();
    let path = skill.join("SKILL.md");
    std::fs::write(
        &path,
        "---\nname: no\ndescription: on\n---\nInstructions.\n",
    )
    .unwrap();
    let loaded = skilltest_core::load_skill(&skill).unwrap();
    assert_eq!(loaded.name, "no");
    assert_eq!(loaded.description, "on");
    std::fs::write(
        &path,
        "---\nname: no\ndescription: A useful description of this skill.\n---\nInstructions.\n",
    )
    .unwrap();
    let out = Command::new(skilltest())
        .arg("validate")
        .arg(&skill)
        .args(["--format", "json"])
        .output()
        .unwrap();
    assert_eq!(out.status.code(), Some(0), "{out:?}");
    for frontmatter in ["name: [", "<<: {}\nname: no"] {
        std::fs::write(&path, format!("---\n{frontmatter}\n---\nInstructions.\n")).unwrap();
        let error = skilltest_core::load_skill(&skill).unwrap_err().to_string();
        assert!(error.contains(path.to_str().unwrap()), "{error}");
        assert!(
            error.contains("line") && error.contains("column"),
            "{error}"
        );
        assert!(!error.contains('\n'), "{error}");
        let out = Command::new(skilltest())
            .arg("validate")
            .arg(&skill)
            .args(["--format", "json"])
            .output()
            .unwrap();
        assert_eq!(out.status.code(), Some(1));
        let report: Value = serde_json::from_slice(&out.stdout).unwrap();
        let finding = report["findings"]
            .as_array()
            .unwrap()
            .iter()
            .find(|finding| {
                finding["message"]
                    .as_str()
                    .unwrap()
                    .contains("frontmatter is not valid YAML")
            })
            .unwrap();
        let message = finding["message"].as_str().unwrap();
        assert!(
            message.contains("line") && message.contains("column"),
            "{finding}"
        );
        assert!(!message.contains('\n'), "{finding}");
        assert_eq!(finding["skill"], skill.to_str().unwrap());
    }
    std::fs::remove_dir_all(dir).unwrap();
}
