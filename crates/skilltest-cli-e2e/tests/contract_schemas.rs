//! The two wire contracts besides the `--format json` report, held against what
//! the **built** binary actually writes and accepts:
//!
//! - the `--format json-stream` line envelope (`schemas/stream.schema.json`,
//!   from which both SDKs' stream types are generated), and
//! - the custom command-provider protocol (`schemas/provider_request.schema.json`
//!   and `schemas/provider_response.schema.json`, docs/protocol.md §2).
//!
//! Each golden must equal what `skilltest schema <target>` emits, and every line
//! the CLI streams, every request it sends a provider and every response the
//! reference provider returns must validate against it — so neither the Rust
//! types, the goldens, the SDKs' generated types nor the fake provider can drift
//! from the bytes on the wire. The failure path: a provider response the schema
//! rejects is refused by the CLI with exit 3 and a structured error.

#![cfg(unix)]

mod common;

use std::io::Write as _;
use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::sync::atomic::{AtomicU64, Ordering};

use serde_json::{json, Value};

fn skilltest() -> PathBuf {
    common::built_bin("skilltest")
}

fn fake_provider() -> PathBuf {
    common::built_bin("skilltest-fake-provider")
}

fn case(name: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../tests/fixtures/cases")
        .join(name)
}

fn temp_dir(tag: &str) -> PathBuf {
    static N: AtomicU64 = AtomicU64::new(0);
    let dir = std::env::temp_dir().join(format!(
        "skilltest-contract-{}-{tag}-{}",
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

/// A checked-in golden from `schemas/`.
fn golden(file: &str) -> Value {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../schemas")
        .join(file);
    let text = std::fs::read_to_string(&path)
        .unwrap_or_else(|e| panic!("cannot read {}: {e}", path.display()));
    serde_json::from_str(&text).expect("golden is valid JSON")
}

/// A draft-07 validator for `schema`'s root, or — with `definition` — for one
/// of its definitions (keeping the rest so its `$ref`s still resolve).
fn validator(schema: &Value, definition: Option<&str>) -> jsonschema::Validator {
    let root = match definition {
        None => schema.clone(),
        Some(name) => {
            assert!(
                schema["definitions"].get(name).is_some(),
                "the schema defines `{name}`"
            );
            json!({
                "$ref": format!("#/definitions/{name}"),
                "definitions": schema["definitions"],
            })
        }
    };
    jsonschema::draft7::new(&root).expect("the golden is a valid draft-07 schema")
}

fn assert_valid(validator: &jsonschema::Validator, instance: &Value, what: &str) {
    let errors: Vec<String> = validator
        .iter_errors(instance)
        .map(|e| format!("{e} at {}", e.instance_path()))
        .collect();
    assert!(
        errors.is_empty(),
        "{what} violates its schema: {errors:?}\n{instance}"
    );
}

/// `skilltest schema <target>` must equal the checked-in golden.
fn assert_schema_matches_golden(target: &str, file: &str) {
    let out = Command::new(skilltest())
        .args(["schema", target])
        .output()
        .expect("skilltest schema executes");
    assert!(out.status.success(), "schema {target} exits 0");
    let emitted: Value = serde_json::from_slice(&out.stdout).expect("schema is valid JSON");
    assert_eq!(
        emitted,
        golden(file),
        "schemas/{file} is out of date with the Rust types — run `just gen-contract` and commit \
         the result"
    );
}

#[test]
fn stream_and_provider_schemas_match_checked_in_goldens() {
    assert_schema_matches_golden("stream", "stream.schema.json");
    assert_schema_matches_golden("provider-request", "provider_request.schema.json");
    assert_schema_matches_golden("provider-response", "provider_response.schema.json");
}

/// Run `case` on `--format json-stream` against `provider`; return the exit
/// code and the parsed lines.
fn stream(case: &Path, provider: &Path) -> (Option<i32>, Vec<Value>) {
    let out = Command::new(skilltest())
        .arg("run")
        .arg(case)
        .arg("--provider")
        .arg(provider)
        .args(["--format", "json-stream"])
        .output()
        .expect("skilltest run executes");
    let lines = String::from_utf8(out.stdout)
        .expect("stdout is utf8")
        .lines()
        .filter(|l| !l.trim().is_empty())
        .map(|l| serde_json::from_str(l).expect("each line is one JSON object"))
        .collect();
    (out.status.code(), lines)
}

#[test]
fn every_json_stream_line_validates_against_the_stream_schema() {
    let line_schema = validator(&golden("stream.schema.json"), None);

    // Events then a passing result; a failing eval's result; and the terminal
    // error line of a run whose provider cannot start.
    let (code, events_run) = stream(&case("tool_events.yaml"), &fake_provider());
    assert_eq!(code, Some(0));
    let (code, failing_run) = stream(&case("greet_fail.yaml"), &fake_provider());
    assert_eq!(code, Some(1));
    let (code, error_run) = stream(
        &case("greet_pass.yaml"),
        Path::new("/no/such/skilltest-provider"),
    );
    assert_eq!(code, Some(3));

    let mut kinds = Vec::new();
    for line in events_run.iter().chain(&failing_run).chain(&error_run) {
        assert_valid(&line_schema, line, "a json-stream line");
        kinds.push(line["type"].as_str().unwrap().to_string());
    }
    for kind in ["event", "result", "error"] {
        assert!(
            kinds.iter().any(|k| k == kind),
            "the runs cover a `{kind}` line"
        );
    }

    // Non-vacuous: the schema refuses the lines an SDK could not type — an
    // event missing its turn, and a line with no known `type`.
    let mut no_turn = events_run[0].clone();
    no_turn.as_object_mut().unwrap().remove("turn");
    assert!(!line_schema.is_valid(&no_turn), "an event needs `turn`");
    assert!(
        !line_schema.is_valid(&json!({"type": "progress", "case": "x"})),
        "an unknown line type is outside the contract"
    );
}

#[test]
fn provider_traffic_validates_against_the_protocol_schemas() {
    // Record the real traffic between the CLI and the reference provider: each
    // call appends its request line, then its response line.
    let dir = temp_dir("traffic");
    let log = dir.join("traffic.jsonl");
    let recorder = script(
        &dir,
        "recording-provider",
        &format!(
            "req=$(mktemp) && out=$(mktemp) || exit 1\ncat > \"$req\"\n'{fake}' < \"$req\" > \
             \"$out\"\nstatus=$?\ncat \"$req\" \"$out\" >> '{log}'\ncat \"$out\"\nrm -f \"$req\" \
             \"$out\"\nexit $status\n",
            fake = fake_provider().display(),
            log = log.display(),
        ),
    );
    // Together: respond with and without a mocks block, the simulated user,
    // and boolean and numeric judges.
    for name in [
        "mock_stub.yaml",
        "booking_multiturn.yaml",
        "greet_numeric.yaml",
        "greet_pass.yaml",
    ] {
        let (code, _) = stream(&case(name), &recorder);
        assert_eq!(code, Some(0), "{name} passes through the recorder");
    }

    let request_schema = golden("provider_request.schema.json");
    let response_schema = golden("provider_response.schema.json");
    let requests = validator(&request_schema, None);
    let respond = validator(&response_schema, Some("RespondResponse"));
    let user = validator(&response_schema, Some("UserResponse"));
    let judge = validator(&response_schema, Some("JudgeResponse"));

    let text = std::fs::read_to_string(&log).expect("the recorder logged traffic");
    let lines: Vec<Value> = text
        .lines()
        .map(|l| serde_json::from_str(l).expect("each logged line is one JSON object"))
        .collect();
    assert_eq!(lines.len() % 2, 0, "every request has its response");
    let mut seen = Vec::new();
    for pair in lines.chunks(2) {
        let (request, response) = (&pair[0], &pair[1]);
        assert_valid(&requests, request, "a provider request");
        let op = request["op"].as_str().expect("a request carries its op");
        let response_validator = match op {
            "respond" => &respond,
            "user" => &user,
            "judge" => &judge,
            other => panic!("unexpected op `{other}`"),
        };
        assert_valid(response_validator, response, "a provider response");
        seen.push(match op {
            "respond" if request.get("mocks").is_some() => "respond+mocks",
            "judge" if request.get("min").is_some() => "judge+scale",
            other => other,
        });
    }
    for op in ["respond", "respond+mocks", "user", "judge", "judge+scale"] {
        assert!(seen.contains(&op), "the traffic covers `{op}`: {seen:?}");
    }
}

#[test]
fn a_response_outside_the_provider_schema_is_refused() {
    // A provider whose `respond` answer lacks the required `message`: the schema
    // rejects it, and the CLI refuses it the same way — a provider error (exit
    // 3) with the structured error on stdout, never a silently defaulted turn.
    let malformed = json!({ "done": true });
    let respond = validator(
        &golden("provider_response.schema.json"),
        Some("RespondResponse"),
    );
    assert!(
        !respond.is_valid(&malformed),
        "the schema requires `message`"
    );

    let dir = temp_dir("malformed");
    let provider = script(
        &dir,
        "malformed-provider",
        &format!("cat > /dev/null\necho '{malformed}'\n"),
    );
    let out: Output = Command::new(skilltest())
        .arg("run")
        .arg(case("greet_pass.yaml"))
        .arg("--provider")
        .arg(&provider)
        .args(["--format", "json"])
        .output()
        .expect("skilltest run executes");
    assert_eq!(out.status.code(), Some(3), "a protocol violation is exit 3");
    let error: Value = serde_json::from_slice(&out.stdout).expect("stdout is the JSON error");
    assert_valid(
        &validator(&golden("error.schema.json"), None),
        &error,
        "the structured error",
    );
    assert_eq!(error["code"], "provider");
    assert_eq!(error["context"], "respond");
    assert!(
        error["message"]
            .as_str()
            .unwrap()
            .contains("missing field `message`"),
        "the error names the violation: {error}"
    );
}
