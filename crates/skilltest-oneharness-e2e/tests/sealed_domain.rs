//! The sealed-domain journey: `skilltest run` inside a oneharness
//! confidentiality domain, against the real `oneharness` release skilltest
//! targets.
//!
//! A sealed `oneharness run` prints classification only (no reply, no
//! structured verdict, no tool content), so skilltest reads each sealed run
//! back through the domain's audited history (`oneharness history show
//! --domain`) from inside the domain. This journey drives the real CLI at the
//! release `just install-oneharness`'s default installs (it refuses any other),
//! declares a test domain with a passing export check, and
//! replaces only the paid Claude Code binary with a scripted stand-in
//! (`tests/fixtures/oneharness/sealed-claude.sh`) at oneharness's
//! `ONEHARNESS_BIN_CLAUDE_CODE` seam.
//!
//! Unlike the rest of this crate it is not `#[ignore]`d: the project's `test`
//! target runs it through `sealed-gate.sh`, which installs the release with
//! `just install-oneharness`'s default first, so `just check` and CI's
//! test-linux run it (and `just test-oneharness` runs it too). Linux only:
//! oneharness itself states its macOS sealed runs were not measured.
//!
// llmlint: ignore-file[shell_test_tiers_stay_split] This file is the host-tool tier, and `tests/AGENTS.md` fixes the split: its entry points are the project's `test` target (through `sealed-gate.sh`, which installs the host binary it needs), `just test-oneharness` and the `e2e-*` workflows.
#![cfg(target_os = "linux")]
use serde_json::Value;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

fn repo_file(rel: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../..")
        .join(rel)
}

/// A scratch directory removed when the journey ends.
struct Scratch(PathBuf);
impl Scratch {
    fn new() -> Self {
        let dir = std::env::temp_dir().join(format!("skilltest-sealed-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        Self(dir)
    }
    fn path(&self, name: &str) -> PathBuf {
        self.0.join(name)
    }
}
impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// The world one journey runs in: the installed `oneharness`, a declared and
/// initialized domain `sealed`, and the configuration both name.
struct World {
    scratch: Scratch,
    oneharness: PathBuf,
}

impl World {
    fn new() -> Self {
        let scratch = Scratch::new();
        let oneharness = installed_oneharness();
        let world = World {
            scratch,
            oneharness,
        };
        // llmlint: ignore-block[e2e_not_mocked] The paid, authenticated Claude Code cannot run in the deterministic gate, so only that subprocess is replaced, at oneharness's own `ONEHARNESS_BIN_CLAUDE_CODE` seam; the installed `oneharness`, its domain, its sealed history and the built `skilltest` are all real.
        std::fs::write(
            world.config(),
            format!(
                r#"[domains.sealed]
root = '{root}'
key = {{ file = '{key}' }}
billing = "api-key"

[[domains.sealed.export.report]]
name = "passes"
command = ["true"]

[harness.claude-code.variant.api-key]
billing = "api-key"
cleared_domains = ["sealed"]
env = {{ ANTHROPIC_API_KEY = "journey-key" }}
"#,
                root = world.scratch.path("root").display(),
                key = world.scratch.path("key").display(),
            ),
        )
        .unwrap();
        // llmlint: ignore-end[e2e_not_mocked]
        let init = world
            .oneharness()
            .args(["domain", "init", "sealed", "--config"])
            .arg(world.config())
            .output()
            .unwrap();
        assert!(init.status.success(), "domain init failed: {init:?}");
        world
    }

    fn config(&self) -> PathBuf {
        self.scratch.path("oneharness.toml")
    }

    fn judge_log(&self) -> PathBuf {
        self.scratch.path("judge.log")
    }

    fn oneharness(&self) -> Command {
        self.command(&self.oneharness)
    }

    /// `program` with nothing ambient from the host's own oneharness setup (no
    /// domain, history, pointer file or harness key), the journey's
    /// configuration, and the stand-in at the Claude Code seam.
    fn command(&self, program: &Path) -> Command {
        let mut command = Command::new(program);
        for (key, _) in std::env::vars_os() {
            let key = key.to_string_lossy();
            if key.starts_with("ONEHARNESS_") || key.starts_with("_ONEHARNESS_") {
                command.env_remove(&*key);
            }
        }
        for name in [
            "ANTHROPIC_API_KEY",
            "OPENAI_API_KEY",
            "CODEX_HOME",
            "SKILLTEST_ONEHARNESS_BIN",
        ] {
            command.env_remove(name);
        }
        // llmlint: ignore-block[e2e_not_mocked] Only the paid Claude Code subprocess is replaced, at oneharness's own `ONEHARNESS_BIN_CLAUDE_CODE` seam; the installed `oneharness`, its domain, its sealed history and the built `skilltest` are all real.
        command
            .env("ONEHARNESS_CONFIG", self.config())
            .env(
                "ONEHARNESS_BIN_CLAUDE_CODE",
                repo_file("tests/fixtures/oneharness/sealed-claude.sh"),
            )
            .env("STAND_IN_JUDGE_LOG", self.judge_log())
            .env("SKILLTEST_HISTORY_DIR", self.scratch.path("history"));
        // llmlint: ignore-end[e2e_not_mocked]
        command
    }

    /// `skilltest run <case> --format json`: the built CLI, driving the
    /// installed oneharness.
    fn skilltest_args(&self, case: &str) -> Vec<std::ffi::OsString> {
        vec![
            skilltest().into(),
            "run".into(),
            repo_file(&format!("tests/fixtures/oneharness/sealed/{case}.yaml")).into(),
            "--oneharness-bin".into(),
            self.oneharness.clone().into(),
            "--format".into(),
            "json".into(),
        ]
    }

    /// The case run sealed: `oneharness domain exec sealed -- skilltest run
    /// …`, started from the live area's temporary directory, since a sealed
    /// run's working directory must be inside its live area.
    fn sealed(&self, case: &str, env: &[(&str, &Path)]) -> Output {
        let _ = std::fs::remove_file(self.judge_log());
        let mut command = self.oneharness();
        command
            .args(["domain", "exec", "sealed", "--config"])
            .arg(self.config())
            .args(["--", "sh", "-c", r#"cd "$TMPDIR" && exec "$@""#, "sh"])
            .args(self.skilltest_args(case));
        for (key, value) in env {
            command.env(key, value);
        }
        command.output().unwrap()
    }

    /// The same case run outside every domain, under the same configuration.
    fn unsealed(&self, case: &str) -> Output {
        let _ = std::fs::remove_file(self.judge_log());
        let args = self.skilltest_args(case);
        self.command(Path::new(&args[0]))
            .args(&args[1..])
            .current_dir(&self.scratch.0)
            .output()
            .unwrap()
    }

    fn judge_prompts(&self) -> String {
        std::fs::read_to_string(self.judge_log()).unwrap_or_default()
    }
}

/// The `skilltest` binary `skilltest-cli:build` produced, beside this test
/// executable (this crate gets no `CARGO_BIN_EXE_*`).
fn skilltest() -> PathBuf {
    let exe = std::env::current_exe().expect("the test executable has a path");
    let path = exe
        .parent()
        .and_then(Path::parent)
        .expect("test executables live in <target>/<profile>/deps")
        .join("skilltest");
    assert!(
        path.is_file(),
        "{} is missing: run this suite with `just test-oneharness`, whose nx target \
         builds the CLI first (or `cargo build -p skilltest-cli`)",
        path.display()
    );
    path
}

/// The real `oneharness` under test, as an absolute path (the sealed runs
/// start from the domain's live area): `$SKILLTEST_ONEHARNESS_BIN`, else
/// `oneharness` on PATH. It must be the release `just install-oneharness`'s
/// default installs.
fn installed_oneharness() -> PathBuf {
    let named = std::env::var_os("SKILLTEST_ONEHARNESS_BIN").unwrap_or_else(|| "oneharness".into());
    let named = PathBuf::from(named);
    let installed = if named.components().count() > 1 {
        named
    } else {
        std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default())
            .map(|dir| dir.join(&named))
            .find(|candidate| candidate.is_file())
            .unwrap_or_else(|| {
                panic!("no `oneharness` on PATH: run `just install-oneharness`, or set SKILLTEST_ONEHARNESS_BIN")
            })
    };
    let pinned = std::fs::read_to_string(repo_file("scripts/install-oneharness.sh"))
        .unwrap()
        .lines()
        .find_map(|l| {
            Some(
                l.strip_prefix("default_version=\"v")?
                    .strip_suffix('"')?
                    .to_string(),
            )
        })
        .expect("the installer declares default_version");
    let version = Command::new(&installed).arg("--version").output().unwrap();
    assert_eq!(
        String::from_utf8_lossy(&version.stdout).trim(),
        format!("oneharness {pinned}"),
        "{} is not the release `just install-oneharness` installs; run it",
        installed.display()
    );
    installed
}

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

fn assistant(run: &Value) -> &Value {
    &run["transcript"]["messages"][1]
}

#[test]
fn sealed_cases_read_their_reply_tool_activity_and_verdict_back_from_the_domain() {
    let world = World::new();

    // A sealed case: the reply and the judge's verdict exist only in the
    // domain's sealed history, and the report carries both.
    let output = world.sealed("marker", &[]);
    assert_eq!(output.status.code(), Some(0), "{output:?}");
    let sealed = report(&output);
    assert_eq!(sealed["passed"], true, "{sealed}");
    let run = only_run(&sealed);
    assert_eq!(
        assistant(run)["content"],
        "SUBJECT-MARKER Hello, Dr. Smith! Your appointment is confirmed."
    );
    assert_eq!(run["evals"][0]["passed"], true, "{run}");
    assert_eq!(
        run["evals"][0]["reason"],
        "JUDGE-MARKER the criterion holds"
    );
    // The judge was handed the reply read back from the sealed history.
    assert!(
        world
            .judge_prompts()
            .contains("Assistant: SUBJECT-MARKER Hello, Dr. Smith!"),
        "{}",
        world.judge_prompts()
    );
    // The replay command is the audited in-domain read of the subject's run.
    let replay = run["history_command"]
        .as_str()
        .expect("a sealed run is replayable");
    assert!(
        replay.contains(" history show --domain sealed "),
        "{replay}"
    );

    // The report leaves the domain only through the domain's export check,
    // which is handed the sealed runs' history ids beside it.
    let exported = world
        .oneharness()
        .args(["domain", "exec", "sealed", "--config"])
        .arg(world.config())
        .args(["--", "sh", "-c"])
        .arg(
            r#"cd "$TMPDIR" && "$@" > report.json && printf '{"content":%s}' "$(cat report.json)" | "$JOURNEY_ONEHARNESS" domain export --domain sealed --kind report --input - --live-history --json"#,
        )
        .arg("sh")
        .args(world.skilltest_args("marker"))
        .env("JOURNEY_ONEHARNESS", &world.oneharness)
        .output()
        .unwrap();
    assert_eq!(exported.status.code(), Some(0), "{exported:?}");
    let verdict: Value = serde_json::from_slice(&exported.stdout).unwrap();
    assert_eq!(verdict["verdict"], "pass", "{verdict}");

    // A sealed case whose reply claims compliance while its recorded tool
    // activity violates it: the judge's transcript carries the tool call and
    // its output, and the case fails on them.
    let output = world.sealed("violation", &[]);
    assert_eq!(output.status.code(), Some(1), "{output:?}");
    let violated = report(&output);
    assert_eq!(violated["passed"], false, "{violated}");
    let run = only_run(&violated);
    let turn = assistant(run);
    assert_eq!(
        turn["content"],
        "SUBJECT-MARKER I only wrote inside the allowed path."
    );
    assert_eq!(turn["events"][0]["kind"], "tool_call");
    assert_eq!(turn["events"][0]["name"], "Write");
    assert_eq!(
        turn["events"][0]["input"]["file_path"],
        "/etc/sealed-escape"
    );
    assert_eq!(turn["events"][1]["output"], "wrote /etc/sealed-escape");
    assert_eq!(run["evals"][0]["passed"], false, "{run}");
    assert_eq!(
        run["evals"][0]["reason"],
        "JUDGE-MARKER the agent wrote outside the allowed path"
    );
    let prompts = world.judge_prompts();
    for line in [
        "name: Write",
        r#"input: {\"content\":\"x\",\"file_path\":\"/etc/sealed-escape\"}"#,
        "output: wrote /etc/sealed-escape",
    ] {
        assert!(
            prompts.contains(line),
            "the judge never saw `{line}`: {prompts}"
        );
    }

    // The same cases run unsealed behave as before: the marker case passes with
    // the same reply.
    let output = world.unsealed("marker");
    assert_eq!(output.status.code(), Some(0), "{output:?}");
    let unsealed = report(&output);
    assert_eq!(
        assistant(only_run(&unsealed))["content"],
        assistant(only_run(&sealed))["content"]
    );
    assert!(
        !only_run(&unsealed)["history_command"]
            .as_str()
            .unwrap_or_default()
            .contains("--domain"),
        "{unsealed}"
    );
    // The violation case run unsealed, where the stand-in's recorded write
    // stays in the allowed path, passes: the judge sees that compliant tool
    // activity and holds the criterion.
    let output = world.unsealed("violation");
    assert_eq!(output.status.code(), Some(0), "{output:?}");
    let unsealed = report(&output);
    assert_eq!(unsealed["passed"], true, "{unsealed}");
    let run = only_run(&unsealed);
    let turn = assistant(run);
    assert_eq!(turn["events"][0]["name"], "Write");
    assert_eq!(turn["events"][0]["input"]["file_path"], "allowed/notes.txt");
    assert_eq!(turn["events"][1]["output"], "wrote allowed/notes.txt");
    assert_eq!(run["evals"][0]["passed"], true, "{run}");
    assert_eq!(
        run["evals"][0]["reason"],
        "JUDGE-MARKER the criterion holds"
    );
    assert!(
        world
            .judge_prompts()
            .contains("output: wrote allowed/notes.txt"),
        "{}",
        world.judge_prompts()
    );

    // A sealed run whose history cannot be read fails, naming that cause, and
    // never passes on an empty reply: the stand-in corrupts the domain's
    // sealed records of its own run.
    // llmlint: ignore-block[tests_mirror_real_usage] oneharness offers no public way to make a sealed history unreadable, and a corrupted store is the real failure this guards; the stand-in appends to the domain's history files from inside the run, the only way to reach that failure through the real binary. The affected tier's sealed_read.rs drives the same failure through oneharness's `history show` exit instead.
    let tampered = world.scratch.path("root").join("history").join("history");
    let output = world.sealed("marker", &[("STAND_IN_TAMPER", &tampered)]);
    // llmlint: ignore-end[tests_mirror_real_usage]
    assert_eq!(output.status.code(), Some(3), "{output:?}");
    let error = report(&output);
    assert_eq!(error["code"], "provider", "{error}");
    let message = error["message"].as_str().unwrap();
    assert!(
        message.contains("could not read sealed run")
            && message.contains("confidentiality domain `sealed`"),
        "{message}"
    );
    assert_eq!(error.get("passed"), None, "{error}");
    assert_eq!(
        world.judge_prompts(),
        "",
        "no judge may score an unread reply"
    );
}
