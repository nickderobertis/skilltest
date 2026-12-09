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

#[test]
fn a_multi_turn_run_lists_each_invoked_skill_once_in_the_order_it_first_ran() {
    // Turn one selects the scheduler; the simulated user's reply makes turns
    // two and three select the reminders skill.
    let run = run(
        "turns",
        &fixture("turns/across_turns.yaml"),
        &["--format", "json"],
    );
    assert_eq!(
        run.output.status.code(),
        Some(0),
        "stderr: {}",
        run.stderr()
    );
    let report = run.json();
    assert_eq!(report["runs"][0]["turns"], 3, "{report:#}");
    assert_eq!(
        report["runs"][0]["evals"][0]["detail"]["skills_invoked"],
        serde_json::json!(["scheduler", "reminders"]),
        "{report:#}"
    );
}

#[test]
fn one_turn_reporting_no_invocations_leaves_the_whole_run_without_an_answer() {
    // The first turn reports the scheduler, which would pass on its own; the
    // second reports nothing, so what the run invoked is unknown.
    let run = run(
        "turns-null",
        &fixture("turns/unreported_later.yaml"),
        &["--format", "json"],
    );
    assert_eq!(
        run.output.status.code(),
        Some(3),
        "stderr: {}",
        run.stderr()
    );
    assert_eq!(
        run.ops(),
        ["respond", "user", "respond"],
        "both turns ran before the run was refused"
    );
    let message = run.json()["message"].as_str().unwrap().to_owned();
    assert!(
        message.contains("platform `demo` did not report which skills the run invoked"),
        "{message}"
    );
}

/// The workspace copies left under `tmp`, which a run was pointed at as its
/// temporary directory.
fn copies_left_in(tmp: &Path) -> Vec<String> {
    std::fs::read_dir(tmp)
        .unwrap()
        .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
        .filter(|name| name.starts_with("skilltest-workspace-"))
        .collect()
}

/// `skilltest run <path>` against the fake provider with `tmp` as the
/// process's temporary directory, so the test can see what the run left there.
// llmlint: ignore-block[e2e_not_mocked] As `run` above: only the paid model boundary is faked, by `skilltest-fake-provider` speaking the real `CommandProvider` protocol; the copy and its removal, the subject here, are the built CLI's own.
fn run_with_tmp(tmp: &Path, path: &Path) -> Output {
    Command::new(skilltest())
        .arg("run")
        .arg(path)
        .arg("--provider")
        .arg(common::built_bin("skilltest-fake-provider"))
        .args(["--platform", "demo", "--model", "fake"])
        .env("TMPDIR", tmp)
        .output()
        .expect("skilltest run executes")
}
// llmlint: ignore-end[e2e_not_mocked]

#[cfg(unix)]
#[test]
fn the_copy_is_removed_when_the_run_fails_and_when_the_copy_itself_fails() {
    use std::os::unix::fs::PermissionsExt;

    let scratch = log_path("cleanup");
    let tmp = scratch.parent().unwrap().join("tmp");
    std::fs::create_dir_all(&tmp).unwrap();

    // A passing run, to show the copy really is made under `tmp`: the provider
    // log names it, and it is gone afterwards.
    let passed = run_with_tmp(&tmp, &fixture("cases/books_visit.yaml"));
    assert_eq!(passed.status.code(), Some(0));
    assert_eq!(copies_left_in(&tmp), Vec::<String>::new());

    // The provider's turn ends in an environment error.
    let failed = run_with_tmp(&tmp, &fixture("unreported.yaml"));
    assert_eq!(failed.status.code(), Some(3));
    assert_eq!(copies_left_in(&tmp), Vec::<String>::new());

    // The copy fails part-way: one file of the workspace cannot be read.
    let workspace = scratch.parent().unwrap().join("workspace");
    let skill = workspace.join(".claude/skills/scheduler");
    std::fs::create_dir_all(&skill).unwrap();
    std::fs::write(workspace.join("AGENTS.md"), "# Front desk\n").unwrap();
    std::fs::write(
        skill.join("SKILL.md"),
        "---\nname: scheduler\ndescription: Books a visit.\n---\n\n# Scheduler\n",
    )
    .unwrap();
    let locked = workspace.join("zz-locked.txt");
    std::fs::write(&locked, "secret\n").unwrap();
    std::fs::set_permissions(&locked, std::fs::Permissions::from_mode(0o000)).unwrap();
    if std::fs::read(&locked).is_ok() {
        // A superuser reads past the mode bits, so the copy cannot be made to fail this way.
        return;
    }
    let case = scratch.parent().unwrap().join("case.yaml");
    std::fs::write(
        &case,
        "skill: ./workspace/.claude/skills/scheduler\nworkspace: ./workspace\ninput: book a visit\nevals:\n  - type: invoked\n",
    )
    .unwrap();
    let uncopied = run_with_tmp(&tmp, &case);
    let stderr = String::from_utf8_lossy(&uncopied.stderr);
    assert_ne!(uncopied.status.code(), Some(0), "{stderr}");
    assert!(stderr.contains("zz-locked.txt"), "{stderr}");
    assert_eq!(copies_left_in(&tmp), Vec::<String>::new(), "{stderr}");
}

#[cfg(unix)]
#[test]
fn what_the_workspace_links_to_reaches_the_agent_as_files_of_the_copy() {
    // A workspace often links one harness's file names onto another's: an
    // instructions file under a second name, a skills folder under a second
    // root. The agent must find the same files through both — as files of its
    // own copy, so that nothing it writes follows a link out of the copy.
    let scratch = log_path("links");
    let workspace = scratch.parent().unwrap().join("workspace");
    let skill = workspace.join(".claude/skills/scheduler");
    std::fs::create_dir_all(&skill).unwrap();
    std::fs::create_dir_all(workspace.join(".agents")).unwrap();
    let agents = "# Front desk\n<!-- fake-select: book -> scheduler -->\n";
    let skill_md = "---\nname: scheduler\ndescription: Books a visit.\n---\n\n# Scheduler\n";
    std::fs::write(workspace.join("AGENTS.md"), agents).unwrap();
    std::fs::write(skill.join("SKILL.md"), skill_md).unwrap();
    std::os::unix::fs::symlink("AGENTS.md", workspace.join("CLAUDE.md")).unwrap();
    std::os::unix::fs::symlink("../.claude/skills", workspace.join(".agents/skills")).unwrap();
    let case = scratch.parent().unwrap().join("case.yaml");
    std::fs::write(
        &case,
        "skill: ./workspace/.claude/skills/scheduler\nworkspace: ./workspace\ninput: book a visit\nevals:\n  - type: invoked\n",
    )
    .unwrap();

    let run = run("links-run", &case, &["--format", "json"]);
    assert_eq!(
        run.output.status.code(),
        Some(0),
        "stderr: {}",
        run.stderr()
    );
    let respond = &run.requests[0];
    let copy = PathBuf::from(respond["request"]["workspace"].as_str().unwrap());
    assert!(!copy.starts_with(&workspace), "{}", copy.display());
    let files = respond["workspace_files"].as_object().unwrap();
    assert_eq!(files["CLAUDE.md"], agents, "{files:#?}");
    assert_eq!(
        files[".agents/skills/scheduler/SKILL.md"], skill_md,
        "{files:#?}"
    );
    assert_eq!(respond["workspace_links"], serde_json::json!([]));
    // The original is untouched and still links.
    assert_eq!(
        std::fs::read_link(workspace.join("CLAUDE.md")).unwrap(),
        PathBuf::from("AGENTS.md")
    );
}

#[cfg(unix)]
#[test]
fn a_workspace_that_links_back_into_itself_is_refused_and_leaves_no_copy() {
    let scratch = log_path("loop");
    let tmp = scratch.parent().unwrap().join("tmp");
    let workspace = scratch.parent().unwrap().join("workspace");
    let skill = workspace.join(".claude/skills/scheduler");
    std::fs::create_dir_all(&tmp).unwrap();
    std::fs::create_dir_all(&skill).unwrap();
    std::fs::write(workspace.join("AGENTS.md"), "# Front desk\n").unwrap();
    std::fs::write(
        skill.join("SKILL.md"),
        "---\nname: scheduler\ndescription: Books a visit.\n---\n\n# Scheduler\n",
    )
    .unwrap();
    std::os::unix::fs::symlink("..", workspace.join(".claude/up")).unwrap();
    let case = scratch.parent().unwrap().join("case.yaml");
    std::fs::write(
        &case,
        "skill: ./workspace/.claude/skills/scheduler\nworkspace: ./workspace\ninput: book a visit\nevals:\n  - type: invoked\n",
    )
    .unwrap();

    let out = run_with_tmp(&tmp, &case);
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert_eq!(out.status.code(), Some(2), "{stderr}");
    assert!(
        stderr.contains("links back to a folder that contains it"),
        "{stderr}"
    );
    assert_eq!(copies_left_in(&tmp), Vec::<String>::new(), "{stderr}");
}

#[cfg(unix)]
#[test]
fn a_workspace_in_place_case_runs_the_agent_in_the_folder_itself_and_leaves_it_as_it_was() {
    // A caller-prepared project: a linked dependency tree (a relative link to
    // a directory inside the folder, as a workspace package manager installs
    // one) and an instructions file linked under a second name. Run in place,
    // the agent sees both as links, and what it writes stays in the folder.
    let scratch = log_path("in-place");
    let root = scratch.parent().unwrap();
    let tmp = root.join("tmp");
    let workspace = root.join("workspace");
    let skill = workspace.join(".claude/skills/scheduler");
    std::fs::create_dir_all(&tmp).unwrap();
    std::fs::create_dir_all(&skill).unwrap();
    std::fs::create_dir_all(workspace.join("packages/dep")).unwrap();
    std::fs::create_dir_all(workspace.join("node_modules")).unwrap();
    std::fs::write(workspace.join("packages/dep/index.js"), "export {};\n").unwrap();
    std::os::unix::fs::symlink("../packages/dep", workspace.join("node_modules/dep")).unwrap();
    std::fs::write(
        workspace.join("AGENTS.md"),
        "# Front desk\n<!-- fake-select: book -> scheduler -->\n\
         <!-- fake-write: notes.txt booked -->\n",
    )
    .unwrap();
    std::os::unix::fs::symlink("AGENTS.md", workspace.join("CLAUDE.md")).unwrap();
    std::fs::write(
        skill.join("SKILL.md"),
        "---\nname: scheduler\ndescription: Books a visit.\n---\n\n# Scheduler\nBOOKED\n",
    )
    .unwrap();
    let case = root.join("case.yaml");
    std::fs::write(
        &case,
        "skill: ./workspace/.claude/skills/scheduler\nworkspace: ./workspace\n\
         workspace_in_place: true\ninput: book a visit\nevals:\n  - type: invoked\n",
    )
    .unwrap();

    // llmlint: ignore-block[e2e_not_mocked] As `run` above: only the paid model boundary is faked, by `skilltest-fake-provider` speaking the real `CommandProvider` protocol; the folder the built CLI hands the agent, the subject here, is the CLI's own.
    let output = Command::new(skilltest())
        .arg("run")
        .arg(&case)
        .arg("--provider")
        .arg(common::built_bin("skilltest-fake-provider"))
        .args(["--platform", "demo", "--model", "fake", "--format", "json"])
        .env("SKILLTEST_FAKE_PROVIDER_LOG", &scratch)
        .env("TMPDIR", &tmp)
        .output()
        .expect("skilltest run executes");
    // llmlint: ignore-end[e2e_not_mocked]
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert_eq!(output.status.code(), Some(0), "stderr: {stderr}");

    // `invoked` scored the case.
    let report: Value = serde_json::from_slice(&output.stdout).unwrap();
    let outcome = &report["runs"][0]["evals"][0];
    assert_eq!(outcome["label"], "invoked", "{report:#}");
    assert_eq!(outcome["passed"], true, "{report:#}");
    assert_eq!(
        outcome["detail"]["skills_invoked"],
        serde_json::json!(["scheduler"])
    );

    // The provider was handed the folder's own canonical path, saw its links
    // as links, and was not handed the skill's instructions.
    let line: Value = serde_json::from_str(
        std::fs::read_to_string(&scratch)
            .unwrap()
            .lines()
            .next()
            .expect("one request"),
    )
    .unwrap();
    let request = &line["request"];
    assert_eq!(
        request["workspace"].as_str().map(PathBuf::from),
        Some(workspace.canonicalize().unwrap())
    );
    let mut links: Vec<&str> = line["workspace_links"]
        .as_array()
        .unwrap()
        .iter()
        .map(|link| link.as_str().unwrap())
        .collect();
    links.sort_unstable();
    assert_eq!(links, ["CLAUDE.md", "node_modules/dep"]);
    assert_eq!(request["skill"]["instructions"], "");
    assert!(!request.to_string().contains("BOOKED"), "{request}");

    // Afterwards both links are still links pointing where they did, the file
    // the agent wrote is still there, and no copy was made.
    assert_eq!(
        std::fs::read_link(workspace.join("node_modules/dep")).unwrap(),
        PathBuf::from("../packages/dep")
    );
    assert_eq!(
        std::fs::read_link(workspace.join("CLAUDE.md")).unwrap(),
        PathBuf::from("AGENTS.md")
    );
    assert_eq!(
        std::fs::read_to_string(workspace.join("notes.txt")).unwrap(),
        "booked\n"
    );
    assert_eq!(copies_left_in(&tmp), Vec::<String>::new());
    let made: Vec<_> = std::fs::read_dir(&tmp).unwrap().collect();
    assert!(
        made.is_empty(),
        "nothing was created under TMPDIR: {made:?}"
    );
}

#[test]
fn workspace_in_place_without_a_workspace_is_refused_as_invalid_input() {
    let dir = log_path("in-place-no-workspace")
        .parent()
        .unwrap()
        .to_path_buf();
    let case = dir.join("case.yaml");
    std::fs::write(
        &case,
        format!(
            "skill: {}\nworkspace_in_place: true\ninput: hi\nevals:\n  - type: boolean\n    criterion: c\n",
            fixture("workspace/.claude/skills/scheduler").display()
        ),
    )
    .unwrap();
    let run = run("in-place-no-workspace-run", &case, &["--format", "json"]);
    assert_eq!(run.output.status.code(), Some(2), "{}", run.stderr());
    let message = run.json()["message"].as_str().unwrap().to_string();
    assert!(
        message.contains("sets `workspace_in_place` but no `workspace`"),
        "{message}"
    );
    assert!(run.requests.is_empty());
}
