//! Built-CLI journeys for **selection cases**: a case with a `workspace` (a
//! folder holding an AGENTS.md and installed skills) whose `invoked` eval asks
//! whether the agent reached for the skill under test on its own.
//!
//! The fixtures live in `tests/fixtures/selection/`: one workspace with the
//! skill under test (`scheduler`) and a distractor (`reminders`), three
//! prompts in `cases/` that should select it, and the misses beside them. The
//! fake provider reports whichever skills the workspace's `AGENTS.md` scripts
//! for a prompt, and logs each request with the files of the workspace it was
//! handed.

mod common;

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::sync::atomic::{AtomicU64, Ordering};

use serde_json::Value;

fn skilltest() -> PathBuf {
    common::built_bin("skilltest")
}

fn fixture(rel: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../tests/fixtures/selection")
        .join(rel)
}

/// A unique path for one run's provider log.
fn log_path(tag: &str) -> PathBuf {
    static N: AtomicU64 = AtomicU64::new(0);
    let dir = std::env::temp_dir().join(format!(
        "skilltest-selection-{}-{tag}-{}",
        std::process::id(),
        N.fetch_add(1, Ordering::Relaxed)
    ));
    std::fs::create_dir_all(&dir).unwrap();
    dir.join("requests.jsonl")
}

/// One run and every request the provider received during it.
struct Run {
    output: Output,
    requests: Vec<Value>,
}

impl Run {
    fn stderr(&self) -> String {
        String::from_utf8_lossy(&self.output.stderr).into_owned()
    }

    fn json(&self) -> Value {
        serde_json::from_slice(&self.output.stdout).expect("stdout is valid JSON")
    }

    fn ops(&self) -> Vec<&str> {
        self.requests
            .iter()
            .map(|line| line["request"]["op"].as_str().unwrap())
            .collect()
    }
}

// llmlint: ignore-block[e2e_not_mocked] Fakes only the paid model boundary: `skilltest-fake-provider` speaks the real `CommandProvider` protocol in place of a model and a harness, reporting the `skills_invoked` the fixture workspace scripts. The real oneharness binary is driven by crates/skilltest-oneharness-e2e (`just test-oneharness`) and real Claude Code by live/claude (`just test-live`); see docs/e2e.md.
/// Run `skilltest run <path> [extra...]` against the fake provider, logging
/// the provider's requests.
fn run(tag: &str, path: &Path, extra: &[&str]) -> Run {
    let log = log_path(tag);
    let output = Command::new(skilltest())
        .arg("run")
        .arg(path)
        .arg("--provider")
        .arg(common::built_bin("skilltest-fake-provider"))
        .args(["--platform", "demo", "--model", "fake"])
        .args(extra)
        .env("SKILLTEST_FAKE_PROVIDER_LOG", &log)
        .output()
        .expect("skilltest run executes");
    let requests = std::fs::read_to_string(&log)
        .unwrap_or_default()
        .lines()
        .map(|line| serde_json::from_str(line).expect("each log line is JSON"))
        .collect();
    Run { output, requests }
}
// llmlint: ignore-end[e2e_not_mocked]

/// Every file under `dir` by `/`-separated relative path, with its bytes.
fn tree(dir: &Path) -> BTreeMap<String, Vec<u8>> {
    fn walk(root: &Path, dir: &Path, files: &mut BTreeMap<String, Vec<u8>>) {
        for entry in std::fs::read_dir(dir).unwrap() {
            let path = entry.unwrap().path();
            if path.is_dir() {
                walk(root, &path, files);
            } else {
                let relative: Vec<String> = path
                    .strip_prefix(root)
                    .unwrap()
                    .components()
                    .map(|part| part.as_os_str().to_string_lossy().into_owned())
                    .collect();
                files.insert(relative.join("/"), std::fs::read(&path).unwrap());
            }
        }
    }
    let mut files = BTreeMap::new();
    walk(dir, dir, &mut files);
    files
}

#[test]
fn an_invoked_skill_passes_and_exits_zero() {
    let run = run(
        "pass",
        &fixture("cases/books_visit.yaml"),
        &["--format", "json"],
    );
    assert_eq!(
        run.output.status.code(),
        Some(0),
        "stderr: {}",
        run.stderr()
    );
    let report = run.json();
    assert_eq!(report["passed"], true);
    let outcome = &report["runs"][0]["evals"][0];
    assert_eq!(outcome["label"], "invoked");
    assert_eq!(outcome["passed"], true);
    assert_eq!(
        outcome["detail"],
        serde_json::json!({
            "kind": "invoked",
            "skill": "scheduler",
            "invoked": true,
            "skills_invoked": ["scheduler"],
        })
    );
}

#[test]
fn another_skill_or_none_fails_exits_one_and_lists_what_was_invoked() {
    for (case, invoked, sentence) in [
        (
            "misses/other_skill.yaml",
            serde_json::json!(["reminders"]),
            "`scheduler` not invoked; the agent invoked `reminders` instead",
        ),
        (
            "misses/no_skill.yaml",
            serde_json::json!([]),
            "`scheduler` not invoked; the agent invoked no skill",
        ),
    ] {
        let json = run("miss", &fixture(case), &["--format", "json"]);
        assert_eq!(
            json.output.status.code(),
            Some(1),
            "{case}: {}",
            json.stderr()
        );
        let report = json.json();
        assert_eq!(report["passed"], false, "{case}");
        let outcome = &report["runs"][0]["evals"][0];
        assert_eq!(outcome["passed"], false, "{case}");
        assert_eq!(
            outcome["detail"],
            serde_json::json!({
                "kind": "invoked",
                "skill": "scheduler",
                "invoked": false,
                "skills_invoked": invoked,
            }),
            "{case}"
        );
        assert_eq!(outcome["reason"], sentence, "{case}");

        // The human report says the same thing in one line.
        let human = run("miss-human", &fixture(case), &[]);
        assert_eq!(human.output.status.code(), Some(1), "{case}");
        let text = String::from_utf8_lossy(&human.output.stdout).into_owned();
        assert!(
            text.contains(&format!("      - invoked: {sentence}\n")),
            "{case}: {text}"
        );
    }
}

#[test]
fn a_platform_reporting_no_invocations_is_an_environment_error_naming_it() {
    let json = run("null", &fixture("unreported.yaml"), &["--format", "json"]);
    assert_eq!(
        json.output.status.code(),
        Some(3),
        "stderr: {}",
        json.stderr()
    );
    let err = json.json();
    assert_eq!(err["code"], "provider", "{err}");
    assert_eq!(err["context"], "demo", "{err}");
    let message = err["message"].as_str().unwrap();
    assert!(
        message.contains("platform `demo` did not report which skills the run invoked"),
        "the error names the platform: {message}"
    );
    assert_eq!(err["kind"], "other", "{err}");
    // Neither a pass nor a fail: no report was produced.
    assert!(err.get("runs").is_none(), "{err}");

    let human = run("null-human", &fixture("unreported.yaml"), &[]);
    assert_eq!(human.output.status.code(), Some(3));
    assert!(
        human.stderr().contains("platform `demo` did not report"),
        "{}",
        human.stderr()
    );
    // The provider ran; telling the user to install it would send them the wrong way.
    assert!(
        !human.stderr().contains("installed and on PATH"),
        "{}",
        human.stderr()
    );
}

#[test]
fn the_agent_runs_in_a_copy_of_the_workspace_without_the_skills_instructions() {
    let workspace = fixture("workspace");
    let before = tree(&workspace);
    let run = run(
        "copy",
        &fixture("cases/books_visit.yaml"),
        &["--format", "json"],
    );
    assert_eq!(
        run.output.status.code(),
        Some(0),
        "stderr: {}",
        run.stderr()
    );

    // Exactly one `respond`, and no judge: `invoked` is scored from the
    // provider's report alone.
    assert_eq!(run.ops(), ["respond"], "requests: {:?}", run.requests);
    let request = &run.requests[0]["request"];

    // An absolute path that is not the case's folder, and is gone afterwards…
    let handed = PathBuf::from(request["workspace"].as_str().expect("a workspace"));
    assert!(handed.is_absolute(), "{}", handed.display());
    assert_ne!(
        handed.canonicalize().ok(),
        Some(workspace.canonicalize().unwrap()),
        "the agent must not run in the case's own folder"
    );
    assert!(!handed.exists(), "the copy is removed after the run");

    // …but held the workspace's files, byte for byte, while the agent ran.
    let handed_files: BTreeMap<String, Vec<u8>> = run.requests[0]["workspace_files"]
        .as_object()
        .expect("the provider recorded the workspace's files")
        .iter()
        .map(|(path, text)| (path.clone(), text.as_str().unwrap().as_bytes().to_vec()))
        .collect();
    assert_eq!(handed_files, before);

    // The skill is named, but its instructions are not supplied anywhere in
    // the request.
    assert_eq!(request["skill"]["name"], "scheduler");
    assert_eq!(request["skill"]["instructions"], "");
    assert!(
        !request.to_string().contains("BOOKED"),
        "the SKILL.md body must not reach the agent: {request}"
    );

    // The case's folder is byte-identical after the run.
    assert_eq!(tree(&workspace), before);
}

#[test]
fn a_directory_of_selection_cases_reports_each_prompt() {
    let run = run("dir", &fixture("cases"), &["--format", "json"]);
    assert_eq!(
        run.output.status.code(),
        Some(0),
        "stderr: {}",
        run.stderr()
    );
    let report = run.json();
    assert_eq!(report["summary"]["cases"], 3);
    assert_eq!(report["summary"]["passed"], 3);
    // One `respond` per case, each in a copy of its own, and never a judge.
    assert_eq!(run.ops(), ["respond", "respond", "respond"]);
    let copies: std::collections::BTreeSet<&str> = run
        .requests
        .iter()
        .map(|line| line["request"]["workspace"].as_str().unwrap())
        .collect();
    assert_eq!(copies.len(), 3, "each run gets a fresh copy: {copies:?}");
}

#[test]
fn the_streaming_run_scores_a_selection_case_the_same_way() {
    let run = run(
        "stream",
        &fixture("misses/other_skill.yaml"),
        &["--format", "json-stream"],
    );
    assert_eq!(
        run.output.status.code(),
        Some(1),
        "stderr: {}",
        run.stderr()
    );
    let stdout = String::from_utf8_lossy(&run.output.stdout).into_owned();
    let last: Value = serde_json::from_str(stdout.lines().last().expect("a terminal line"))
        .expect("the terminal line is JSON");
    assert_eq!(last["type"], "result");
    assert_eq!(
        last["report"]["runs"][0]["evals"][0]["detail"]["skills_invoked"],
        serde_json::json!(["reminders"])
    );
    assert_eq!(run.ops(), ["respond"]);
}

#[test]
fn invoked_on_a_case_without_a_workspace_is_refused_as_invalid_input() {
    let run = run(
        "no-workspace",
        &fixture("in_force.yaml"),
        &["--format", "json"],
    );
    assert_eq!(
        run.output.status.code(),
        Some(2),
        "stderr: {}",
        run.stderr()
    );
    let err = run.json();
    assert_eq!(err["code"], "usage", "{err}");
    assert!(
        err["message"]
            .as_str()
            .unwrap()
            .contains("`invoked` eval but no `workspace`"),
        "{err}"
    );
    // Refused before any run: the provider was never called.
    assert!(run.requests.is_empty());
}

#[test]
fn a_missing_or_non_directory_workspace_is_refused_as_invalid_input() {
    let dir = log_path("bad-workspace").parent().unwrap().to_path_buf();
    std::fs::write(dir.join("a-file"), "not a folder").unwrap();
    for workspace in ["./nowhere", "./a-file"] {
        let case = dir.join("case.yaml");
        std::fs::write(
            &case,
            format!(
                "skill: {}\nworkspace: {workspace}\ninput: hi\nevals:\n  - type: invoked\n",
                fixture("workspace/.claude/skills/scheduler").display()
            ),
        )
        .unwrap();
        let run = run("bad-workspace-run", &case, &["--format", "json"]);
        assert_eq!(
            run.output.status.code(),
            Some(2),
            "{workspace}: {}",
            run.stderr()
        );
        let message = run.json()["message"].as_str().unwrap().to_string();
        assert!(
            message.contains("`workspace` that is not a directory"),
            "{workspace}: {message}"
        );
        assert!(run.requests.is_empty(), "{workspace}");
    }
}

#[test]
fn a_workspace_in_case_json_resolves_against_the_working_directory() {
    let dir = log_path("case-json").parent().unwrap().to_path_buf();
    let file = dir.join("case.json");
    std::fs::write(
        &file,
        serde_json::json!({
            "name": "from_code",
            "skill": "workspace/.claude/skills/scheduler",
            "workspace": "workspace",
            "input": "Please reschedule my visit",
            "evals": [{ "type": "invoked", "name": "picks the scheduler" }],
        })
        .to_string(),
    )
    .unwrap();
    let log = log_path("case-json-log");
    // llmlint: ignore-block[e2e_not_mocked] As `run` above: only the paid model boundary is faked.
    let output = Command::new(skilltest())
        .current_dir(fixture(""))
        .arg("run")
        .arg("--case-json")
        .arg(&file)
        .arg("--provider")
        .arg(common::built_bin("skilltest-fake-provider"))
        .args(["--platform", "demo", "--model", "fake", "--format", "json"])
        .env("SKILLTEST_FAKE_PROVIDER_LOG", &log)
        .output()
        .expect("skilltest run executes");
    // llmlint: ignore-end[e2e_not_mocked]
    assert_eq!(
        output.status.code(),
        Some(0),
        "stderr: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let report: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(
        report["runs"][0]["evals"][0]["label"],
        "picks the scheduler"
    );
    assert_eq!(report["runs"][0]["evals"][0]["passed"], true);
}
