//! `skilltest-fake-provider` — a deterministic reference implementation of the
//! provider protocol (see `docs/protocol.md`).
//!
//! It calls out to nothing: it reads one JSON request on stdin and writes one
//! JSON response on stdout, using simple, documented rules so the e2e suite can
//! drive the whole framework without a live model.
//!
//! Rules:
//!   * `respond` — replies with the text after a `fake-reply:` marker in the
//!     skill's instructions (or `"ok"` if absent). Never reports `done`. Each
//!     `fake-tool: <name> <command>` marker becomes a normalized `tool_call`
//!     event on the turn (`name` = first token, `input.command` = the rest), so
//!     the e2e suite can exercise the tool-events path deterministically.
//!     When the request carries a `mocks` block, its compiled ruleset is
//!     applied to each scripted call with the same first-match semantics the
//!     oneharness hook uses (`skilltest_core::mock::decide` — one shared
//!     decision engine, so the gate proves the real logic): the response gains
//!     `mock_calls` records (original inputs + verdicts), intercepted events
//!     show post-rewrite reality (a stub's `printf`, a rewrite's input), and a
//!     stub's canned output / a deny's message is appended to the reply text as
//!     `[<tool>] <text>` — the deterministic stand-in for "the model saw the
//!     mocked result". A stub sequence arrives as a rewrite to a counter
//!     command, which is executed through `sh` exactly as a harness's shell
//!     tool would, so successive calls in a run get successive responses.
//!     When the request carries a `workspace` (a selection case), the skill's
//!     instructions are not supplied, so the script is read from the
//!     workspace's `AGENTS.md` instead — the provider "runs the agent there".
//!     The same `fake-reply:` / `fake-tool:` markers apply, and each
//!     `fake-select: <keyword> -> <skills>` marker whose keyword appears in
//!     the latest user message (case-insensitively; first match wins) decides
//!     the response's `skills_invoked`: a comma-separated list of names, `-`
//!     for none (`[]`), or `?` to report nothing (the key is omitted, as a
//!     harness that reports no invocations does). No matching marker reports
//!     `[]`. Each `fake-write: <relative path> <text>` marker writes `<text>`
//!     to that path under the workspace, as an agent editing its project does.
//!   * `SKILLTEST_FAKE_PROVIDER_LOG=<file>` — when set, every request is
//!     appended to the file as one JSON line `{"request": …}`; a request with
//!     a `workspace` also records `"workspace_files"`, each file under it by
//!     relative path with its text, and `"workspace_links"`, the relative
//!     path of each entry that is a link, so a test can see what the agent
//!     was handed after the run's copy is gone.
//!   * `user` — replies with the text after a `say:` marker in the persona (or
//!     `"continue"`). Never stops on its own.
//!   * `judge` — scores against the concatenated assistant text. Backtick-quoted
//!     substrings in the criterion are required to appear; a `turns>=N` token is
//!     true once there have been N assistant turns. Boolean = all-present and
//!     turns-ok. Numeric = the fraction present, mapped onto `[min, max]` (0 if
//!     the turns gate fails).

use std::io::{Read, Write as _};
use std::path::{Path, PathBuf};

use serde::Deserialize;
use serde_json::{json, Value};
use skilltest_core::mock::{
    decide, stub_command, validate_rules, AppliedAction, STUB_SEQUENCE_MARKER,
};
use skilltest_core::{Message, MockAction, Role};

/// One protocol request, owned: the fields these rules read. Parsed rather
/// than picked out of loose JSON so an unknown `op` or judge `kind` is refused
/// instead of falling through to some other operation's rules.
#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "lowercase")]
enum Request {
    Respond {
        skill: Skill,
        #[serde(default)]
        messages: Vec<Message>,
        #[serde(default)]
        mocks: Option<Mocks>,
        #[serde(default)]
        workspace: Option<PathBuf>,
    },
    User {
        persona: String,
    },
    Judge {
        #[serde(flatten)]
        judgement: Judgement,
        criterion: String,
        messages: Vec<Message>,
    },
}

#[derive(Deserialize)]
struct Skill {
    instructions: String,
}

/// The request's `mocks` block; its presence turns the mock channel on.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Mocks {
    /// The compiled ruleset, an explicit `null` for a spy-only run: a block
    /// without the key (a misspelt `rules`) must not read as one. Kept as JSON
    /// because `skilltest_core::mock::decide` takes the ruleset in its wire
    /// form; checked on the way in, since `decide` lets a call through when a
    /// rule does not fit.
    #[serde(deserialize_with = "compiled_rules")]
    rules: Option<Value>,
}

fn compiled_rules<'de, D: serde::Deserializer<'de>>(de: D) -> Result<Option<Value>, D::Error> {
    let rules = Option::<Value>::deserialize(de)?;
    if let Some(rules) = &rules {
        validate_rules(rules).map_err(serde::de::Error::custom)?;
    }
    Ok(rules)
}

/// What a `judge` request asks for; a numeric judgement carries its scale.
#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "lowercase")]
enum Judgement {
    Boolean,
    Numeric { min: f64, max: f64 },
}

fn main() {
    let mut input = String::new();
    if std::io::stdin().read_to_string(&mut input).is_err() {
        emit_error("could not read request from stdin");
    }
    let value: Value = match serde_json::from_str(input.trim()) {
        Ok(value) => value,
        Err(err) => emit_error(&format!("request was not valid JSON: {err}")),
    };
    // Typed first: the log walks the request's workspace, so only a request
    // the protocol defines reaches it.
    let request: Request = match serde_json::from_value(value.clone()) {
        Ok(request) => request,
        Err(err) => emit_error(&format!(
            "request is not one the provider protocol defines: {err}"
        )),
    };
    log_request(&value);

    let response = match request {
        Request::Respond {
            skill,
            messages,
            mocks,
            workspace,
        } => match workspace {
            None => respond(&skill.instructions, mocks.as_ref()),
            Some(workspace) => respond_in_workspace(&workspace, &messages, mocks.as_ref()),
        },
        Request::User { persona } => user(&persona),
        Request::Judge {
            judgement,
            criterion,
            messages,
        } => judge(&judgement, &criterion, &messages),
    };

    println!("{response}");
}

fn respond(instructions: &str, mocks: Option<&Mocks>) -> Value {
    let reply = marker(instructions, "fake-reply:").unwrap_or_else(|| "ok".to_string());
    let calls = tool_calls(instructions);
    let Some(mocks) = mocks else {
        // No mock channel requested: the pre-mock shape, no `mock_calls`.
        let events = plain_events(&calls);
        if events.is_empty() {
            return json!({ "message": reply, "done": false });
        }
        return json!({ "message": reply, "done": false, "events": events });
    };
    let rules = mocks.rules.as_ref();

    let mut events = Vec::new();
    let mut records = Vec::new();
    let mut surfaced: Vec<String> = Vec::new();
    for (index, (name, command)) in calls.iter().enumerate() {
        let input = json!({ "command": command });
        let decision = rules.and_then(|r| decide(r, Some(name), Some(&input)));
        let record_action = decision
            .as_ref()
            .map_or(MockAction::Allow, |(_, action)| action.kind());
        records.push(json!({
            "tool": name,
            "input": input,
            "action": record_action,
            "rule": decision.as_ref().map(|(rule, _)| rule),
        }));
        match decision {
            None => events.push(event(index, name, json!({ "command": command }), None)),
            Some((_, AppliedAction::Deny { message })) => {
                // The call never ran; the model reads the message as the
                // tool's feedback.
                events.push(event(
                    index,
                    name,
                    json!({ "command": command }),
                    Some(format!("denied: {message}")),
                ));
                surfaced.push(format!("[{name}] denied: {message}"));
            }
            Some((_, AppliedAction::Stub { output, exit_code })) => {
                // Post-rewrite reality: the printf stub "ran" and the model
                // received the canned output as the tool's genuine result.
                events.push(event(
                    index,
                    name,
                    json!({ "command": stub_command(output, exit_code) }),
                    Some(format!("{output}\n")),
                ));
                surfaced.push(format!("[{name}] {output}"));
            }
            Some((_, AppliedAction::Rewrite { input })) if is_stub_sequence(input) => {
                // A stub sequence: run the compiled command as the harness's
                // shell would, so the run's counter advances for real and the
                // model receives this call's response.
                let output = run_shell(input);
                events.push(event(index, name, input.clone(), Some(output.clone())));
                surfaced.push(format!("[{name}] {}", output.trim_end()));
            }
            Some((_, AppliedAction::Rewrite { input })) => {
                events.push(event(index, name, input.clone(), None));
                surfaced.push(format!("[{name}] input rewritten to {input}"));
            }
        }
    }
    // Intercepted results surface in the reply text, standing in for "the
    // model relayed what the mocked tool returned" — so evals can assert the
    // canned output reached the conversation.
    let message = if surfaced.is_empty() {
        reply
    } else {
        format!("{reply}\n{}", surfaced.join("\n"))
    };
    if events.is_empty() {
        json!({ "message": message, "done": false, "mock_calls": records })
    } else {
        json!({ "message": message, "done": false, "events": events, "mock_calls": records })
    }
}

/// A selection case's turn: the script comes from the workspace's `AGENTS.md`
/// (no skill instructions are supplied), and its `fake-select:` markers decide
/// which skills the turn reports invoking.
fn respond_in_workspace(workspace: &Path, messages: &[Message], mocks: Option<&Mocks>) -> Value {
    let agents = workspace.join("AGENTS.md");
    let script = match std::fs::read_to_string(&agents) {
        Ok(script) => script,
        Err(err) => emit_error(&format!(
            "could not read {}: {err}; a selection case's workspace needs an AGENTS.md",
            agents.display()
        )),
    };
    let prompt = messages
        .iter()
        .rev()
        .find(|m| m.role == Role::User)
        .map(|m| m.content.to_lowercase())
        .unwrap_or_default();
    write_files(workspace, &script);
    let mut response = respond(&script, mocks);
    if let Some(skills) = selected_skills(&script, &prompt) {
        response["skills_invoked"] = json!(skills);
    }
    response
}

/// Write each `fake-write: <relative path> <text>` marker's text under
/// `workspace`. A path that would leave the workspace is refused.
fn write_files(workspace: &Path, script: &str) {
    for line in script.lines() {
        let Some(idx) = line.find("fake-write:") else {
            continue;
        };
        let rest = line[idx + "fake-write:".len()..]
            .trim()
            .trim_end_matches("-->")
            .trim();
        let (relative, text) = rest.split_once(' ').unwrap_or((rest, ""));
        let relative = Path::new(relative);
        let inside = !relative.as_os_str().is_empty()
            && relative
                .components()
                .all(|part| matches!(part, std::path::Component::Normal(_)));
        if !inside {
            emit_error(&format!(
                "malformed marker `fake-write: {rest}`; write `fake-write: <relative path> <text>` \
                 with a path inside the workspace"
            ));
        }
        let target = workspace.join(relative);
        if let Err(err) = std::fs::write(&target, format!("{text}\n")) {
            emit_error(&format!("could not write {}: {err}", target.display()));
        }
    }
}

/// The `skills_invoked` the workspace script gives `prompt` (already
/// lowercased): the first `fake-select: <keyword> -> <skills>` marker whose
/// keyword the prompt contains. `None` means "report nothing" (`?`).
fn selected_skills(script: &str, prompt: &str) -> Option<Vec<String>> {
    for line in script.lines() {
        let Some(idx) = line.find("fake-select:") else {
            continue;
        };
        let rest = line[idx + "fake-select:".len()..]
            .trim()
            .trim_end_matches("-->")
            .trim();
        let Some((keyword, skills)) = rest.split_once("->") else {
            emit_error(&format!(
                "malformed marker `fake-select: {rest}`; write `fake-select: <keyword> -> <skills>`"
            ));
        };
        // Validated before the keyword is tried, so a marker that can never
        // mean anything is refused whichever prompt arrives: an empty keyword
        // would match every prompt, and an empty name is no skill.
        let keyword = keyword.trim().to_lowercase();
        let selection = match skills.trim() {
            "?" => None,
            "-" => Some(Vec::new()),
            names => Some(
                names
                    .split(',')
                    .map(|name| name.trim().to_string())
                    .collect::<Vec<_>>(),
            ),
        };
        let unnamed = selection
            .as_ref()
            .is_some_and(|names| names.iter().any(String::is_empty));
        if keyword.is_empty() || unnamed {
            emit_error(&format!(
                "malformed marker `fake-select: {rest}`; write `fake-select: <keyword> -> <skills>` \
                 with a keyword and, after the arrow, skill names separated by commas, `-` or `?`"
            ));
        }
        if !prompt.contains(&keyword) {
            continue;
        }
        return selection;
    }
    Some(Vec::new())
}

/// Append the request to `$SKILLTEST_FAKE_PROVIDER_LOG`, when set, with the
/// files of any workspace it names.
fn log_request(request: &Value) {
    let Some(log) = std::env::var_os("SKILLTEST_FAKE_PROVIDER_LOG") else {
        return;
    };
    let mut line = json!({ "request": request });
    if let Some(workspace) = request.get("workspace").and_then(Value::as_str) {
        let mut files = serde_json::Map::new();
        let mut links = Vec::new();
        collect_files(
            Path::new(workspace),
            Path::new(workspace),
            &mut files,
            &mut links,
        );
        line["workspace_files"] = Value::Object(files);
        line["workspace_links"] = json!(links);
    }
    let written = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&log)
        .and_then(|mut file| writeln!(file, "{line}"));
    if let Err(err) = written {
        emit_error(&format!(
            "could not append to SKILLTEST_FAKE_PROVIDER_LOG ({}): {err}",
            Path::new(&log).display()
        ));
    }
}

/// Every file under `dir`, keyed by its `/`-separated path relative to `root`,
/// and the relative path of every entry that is a link. A linked directory is
/// named, not entered.
fn collect_files(
    root: &Path,
    dir: &Path,
    files: &mut serde_json::Map<String, Value>,
    links: &mut Vec<String>,
) {
    let entries = match std::fs::read_dir(dir) {
        Ok(entries) => entries,
        Err(err) => emit_error(&format!("could not list {}: {err}", dir.display())),
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(relative) = path.strip_prefix(root) else {
            continue;
        };
        let key = relative
            .components()
            .map(|part| part.as_os_str().to_string_lossy().into_owned())
            .collect::<Vec<_>>()
            .join("/");
        if entry.file_type().is_ok_and(|kind| kind.is_symlink()) {
            links.push(key);
        } else if path.is_dir() {
            collect_files(root, &path, files, links);
        } else {
            let text = std::fs::read(&path).unwrap_or_default();
            files.insert(key, json!(String::from_utf8_lossy(&text).into_owned()));
        }
    }
}

/// Whether a rewritten input is a compiled stub sequence. The hook hands a
/// sequence over as a plain `rewrite`, so its command's leading marker is the
/// only thing telling it apart from a general rewrite, which must not run.
fn is_stub_sequence(input: &Value) -> bool {
    input
        .get("command")
        .and_then(Value::as_str)
        .is_some_and(|c| c.starts_with(STUB_SEQUENCE_MARKER))
}

/// Run a stub sequence's command once; its stdout is this call's response.
/// The exit code is dropped, as the normalized `tool_call` event has no field
/// for it.
fn run_shell(input: &Value) -> String {
    let command = input.get("command").and_then(Value::as_str).unwrap_or("");
    match std::process::Command::new("sh")
        .args(["-c", command])
        .output()
    {
        Ok(out) => String::from_utf8_lossy(&out.stdout).into_owned(),
        Err(err) => emit_error(&format!("could not run a stub sequence through sh: {err}")),
    }
}

/// One normalized `tool_call` event.
fn event(index: usize, name: &str, input: Value, output: Option<String>) -> Value {
    match output {
        Some(output) => json!({
            "kind": "tool_call",
            "name": name,
            "input": input,
            "output": output,
            "index": index,
        }),
        None => json!({
            "kind": "tool_call",
            "name": name,
            "input": input,
            "index": index,
        }),
    }
}

/// The unmocked events shape (no `mocks` block on the request).
fn plain_events(calls: &[(String, String)]) -> Vec<Value> {
    calls
        .iter()
        .enumerate()
        .map(|(index, (name, command))| event(index, name, json!({ "command": command }), None))
        .collect()
}

/// Parse the instructions' tool markers into scripted `(name, command)` calls:
///   * `fake-tool: <name> <command>` — one call (`name` = first token).
///   * `fake-tools: <N>` — N generic `noop` calls, for exercising streaming
///     backpressure (the CLI short-circuit path) without a huge fixture.
fn tool_calls(instructions: &str) -> Vec<(String, String)> {
    let mut calls: Vec<(String, String)> = Vec::new();
    for line in instructions.lines() {
        if let Some(idx) = line.find("fake-tools:") {
            let rest = line[idx + "fake-tools:".len()..]
                .trim()
                .trim_end_matches("-->")
                .trim();
            if let Ok(count) = rest.parse::<usize>() {
                calls.extend((0..count).map(|_| ("noop".to_string(), String::new())));
            }
        } else if let Some(idx) = line.find("fake-tool:") {
            let rest = line[idx + "fake-tool:".len()..]
                .trim()
                .trim_end_matches("-->")
                .trim();
            let (name, command) = rest.split_once(char::is_whitespace).unwrap_or((rest, ""));
            calls.push((name.to_string(), command.trim().to_string()));
        }
    }
    calls
}

fn user(persona: &str) -> Value {
    let reply = marker(persona, "say:").unwrap_or_else(|| "continue".to_string());
    json!({ "message": reply, "stop": false })
}

fn judge(judgement: &Judgement, criterion: &str, messages: &[Message]) -> Value {
    let assistant_text = assistant_text(messages);
    let assistant_turns = assistant_turns(messages);

    let required = backtick_substrings(criterion);
    let present = required
        .iter()
        .filter(|needle| assistant_text.contains(needle.as_str()))
        .count();
    let turns_ok = match required_turns(criterion) {
        Some(n) => assistant_turns >= n,
        None => true,
    };
    let reason = format!(
        "{present}/{} required substrings present, turns_ok={turns_ok}",
        required.len()
    );

    match *judgement {
        Judgement::Numeric { min, max } => {
            let fraction = if required.is_empty() {
                1.0
            } else {
                present as f64 / required.len() as f64
            };
            let base = if turns_ok { fraction } else { 0.0 };
            json!({ "value": min + (max - min) * base, "reason": reason })
        }
        Judgement::Boolean => {
            json!({ "value": present == required.len() && turns_ok, "reason": reason })
        }
    }
}

/// Concatenate the content of every assistant message.
fn assistant_text(messages: &[Message]) -> String {
    messages
        .iter()
        .filter(|m| m.role == Role::Assistant)
        .map(|m| m.content.as_str())
        .collect::<Vec<_>>()
        .join("\n")
}

fn assistant_turns(messages: &[Message]) -> usize {
    messages
        .iter()
        .filter(|m| m.role == Role::Assistant)
        .count()
}

/// Extract the text after a `marker` on its line, stripping a trailing `-->`
/// (so the marker can live inside an HTML comment in a SKILL.md body).
fn marker(text: &str, marker: &str) -> Option<String> {
    text.lines().find_map(|line| {
        line.find(marker).map(|idx| {
            line[idx + marker.len()..]
                .trim()
                .trim_end_matches("-->")
                .trim()
                .to_string()
        })
    })
}

/// All substrings wrapped in backticks within `text`; a trailing backtick
/// with no partner opens nothing.
fn backtick_substrings(text: &str) -> Vec<String> {
    let pairs = text.matches('`').count() / 2;
    text.split('`')
        .skip(1)
        .step_by(2)
        .take(pairs)
        .filter(|quoted| !quoted.is_empty())
        .map(str::to_string)
        .collect()
}

/// Parse a `turns>=N` token from the criterion, if present.
fn required_turns(criterion: &str) -> Option<usize> {
    let idx = criterion.find("turns>=")?;
    let digits: String = criterion[idx + "turns>=".len()..]
        .chars()
        .take_while(char::is_ascii_digit)
        .collect();
    digits.parse().ok()
}

/// Emit a protocol-level error to stderr and exit non-zero, which the core
/// surfaces as a provider error.
fn emit_error(message: &str) -> ! {
    eprintln!("fake-provider: {message}");
    std::process::exit(1);
}
