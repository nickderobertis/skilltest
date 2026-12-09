//! The provider boundary. `skilltest` never talks to a model directly; a
//! [`Provider`] runs the skill, plays the simulated user, and judges the
//! transcript.
//!
//! There are two real implementations. [`OneharnessProvider`] (the default) runs
//! each prompt on a harness through the
//! [`oneharness`](https://github.com/nickderobertis/oneharness) CLI and parses
//! its JSON. [`CommandProvider`] speaks a small JSON-lines protocol (see
//! `docs/protocol.md`) and backs both the deterministic `skilltest-fake-provider`
//! used by the gate and any custom provider you write. The [`Provider`] trait
//! also lets the runner be unit-tested against an in-memory fake.

use std::io::{BufRead as _, BufReader, Write as _};
use std::ops::ControlFlow;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use serde::{Deserialize, Serialize};

use crate::config::{ApiJudgeConfig, ApiVendor, OneharnessConfig};
use crate::conversation::{Message, Role, ToolEvent, ToolEventKind};
use crate::error::{Error, ProviderErrorKind, Result};
use crate::eval::JudgeValue;
use crate::mock::{parse_spy_log, MockCall, MockPlan};
use crate::protocol::{
    JudgeResponse, MocksPayload, ProviderRequest, RespondResponse, SkillPayload, UserResponse,
};

/// A borrowed view of the skill under test, as sent to the provider.
pub struct SkillRef<'a> {
    pub name: &'a str,
    pub dir: &'a str,
    /// How the agent comes by the skill on this run.
    pub delivery: SkillDelivery<'a>,
}

/// How the agent comes by the skill under test. One or the other: a run that
/// is handed the instructions proves nothing about whether the agent would
/// have selected the skill, so a selection run never carries them.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SkillDelivery<'a> {
    /// The skill is in force: its instructions (the `SKILL.md` body) are
    /// supplied to the agent.
    InForce {
        /// The `SKILL.md` body.
        instructions: &'a str,
    },
    /// A selection case: the agent runs in `dir` — the absolute path of the
    /// run's private copy of the case's `workspace` — and finds the skills
    /// there the way its harness does in any project. No instructions are
    /// supplied.
    Workspace {
        /// The copy's absolute path.
        dir: &'a str,
    },
}

impl<'a> SkillRef<'a> {
    /// The instructions to supply to the agent; `None` on a selection run.
    #[must_use]
    pub fn instructions(&self) -> Option<&'a str> {
        match self.delivery {
            SkillDelivery::InForce { instructions } => Some(instructions),
            SkillDelivery::Workspace { .. } => None,
        }
    }

    /// The directory the agent runs in; `None` unless this is a selection run.
    #[must_use]
    pub fn workspace(&self) -> Option<&'a str> {
        match self.delivery {
            SkillDelivery::InForce { .. } => None,
            SkillDelivery::Workspace { dir } => Some(dir),
        }
    }
}

/// The kind of judgement requested (`"boolean"`/`"numeric"` on the wire).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, schemars::JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum JudgeKind {
    Boolean,
    Numeric,
}

/// A judge query: the criterion, its kind, and (for numeric) the scale.
pub struct JudgeQuery<'a> {
    pub kind: JudgeKind,
    pub criterion: &'a str,
    pub scale: Option<(f64, f64)>,
}

/// Token / cost usage for one provider call.
///
/// Each field is independently optional because not every harness reports every
/// signal (cost is commonly absent on subscription auth; some harnesses report
/// no usage at all). The whole struct is `Option<Usage>` on a turn — `None`
/// means "no signal," not "zero."
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, schemars::JsonSchema)]
pub struct Usage {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub input_tokens: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output_tokens: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cost_usd: Option<f64>,
}

impl Usage {
    /// True iff every field is `None`.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.input_tokens.is_none() && self.output_tokens.is_none() && self.cost_usd.is_none()
    }

    /// Add another sample into this total. `None` values stay `None` until
    /// something reports a real number, at which point they accumulate.
    pub fn add(&mut self, other: &Usage) {
        if let Some(v) = other.input_tokens {
            self.input_tokens = Some(self.input_tokens.unwrap_or(0) + v);
        }
        if let Some(v) = other.output_tokens {
            self.output_tokens = Some(self.output_tokens.unwrap_or(0) + v);
        }
        if let Some(v) = other.cost_usd {
            self.cost_usd = Some(self.cost_usd.unwrap_or(0.0) + v);
        }
    }
}

/// An assistant/skill turn produced by the provider.
#[derive(Debug, Clone, Default)]
pub struct AssistantTurn {
    pub message: String,
    /// The skill signalled it considers the task complete.
    pub done: bool,
    /// Cost/token usage for this call, if the provider reported it.
    pub usage: Option<Usage>,
    /// A session handle the runner can pass back on the next `respond` call to
    /// continue the same conversation against the real harness (only some
    /// harnesses expose this — see `OneharnessProvider::supports_resume`).
    pub session_id: Option<String>,
    /// Normalized tool events the skill took this turn (shell commands, file
    /// edits, tool uses), from oneharness `--events`. Empty when the harness
    /// exposed no tool transcript. Attached to the assistant message so consumers
    /// can analyze — and stream — what the skill *did*.
    pub events: Vec<ToolEvent>,
    /// The mock/spy channel's records for this turn — every observed tool call
    /// with its original input and the verdict applied. `None` when the channel
    /// was off (or the provider has no channel); `Some(vec![])` when it was on
    /// and the turn made no tool calls. The distinction matters: a spy on a
    /// channel-less run must err loudly, not read as "zero calls".
    pub mock_calls: Option<Vec<MockCall>>,
    /// The skills the agent invoked this turn, each by the `name` its
    /// `SKILL.md` front matter declares. `None` when the provider (or the
    /// harness behind it) does not report invocations; `Some(vec![])` when it
    /// does and the turn invoked none. The distinction matters: an `invoked`
    /// eval on a run that reports nothing must err, not read as "not invoked".
    pub skills_invoked: Option<Vec<String>>,
    /// A ready-to-run command that replays this run's recorded history (e.g.
    /// `oneharness history show <name> --history-dir <dir>`), set when the
    /// provider recorded run history for the turn. `None` for providers/configs
    /// that record none. Only the skill-running provider (oneharness, with
    /// history enabled) sets it; the runner lifts it onto the
    /// [`crate::report::CaseRun`] so a past run can be reviewed.
    pub history_command: Option<String>,
}

/// A simulated-user turn produced by the provider.
#[derive(Debug, Clone, Default)]
pub struct UserTurn {
    pub message: String,
    /// The simulated user chose to end the conversation.
    pub stop: bool,
    pub usage: Option<Usage>,
}

/// A judge verdict: the raw value (bool or number) plus the stated reason.
#[derive(Debug, Clone)]
pub struct JudgeVerdict {
    pub value: JudgeValue,
    pub reason: String,
    pub usage: Option<Usage>,
}

/// The provider boundary.
pub trait Provider {
    /// Run one assistant/skill turn given the conversation so far. `session`,
    /// when `Some`, is a handle returned by a previous `respond` call on this
    /// run that the provider may use to continue the same harness session
    /// (e.g. via `oneharness run --resume`); providers that don't support
    /// continuation should ignore it.
    ///
    /// # Errors
    /// [`Error::Provider`] if the command fails or returns malformed output.
    fn respond(
        &self,
        platform: &str,
        model: &str,
        skill: &SkillRef<'_>,
        messages: &[Message],
        session: Option<&str>,
    ) -> Result<AssistantTurn>;

    /// Like [`Provider::respond`], but delivers each normalized tool event to
    /// `on_event` as it is observed, so a caller can stream events live and
    /// short-circuit. `on_event` returns [`ControlFlow::Break`] to abort the
    /// turn — the provider tears down the harness and returns the partial turn.
    ///
    /// The default implementation runs the buffered [`Provider::respond`] and
    /// replays the finished turn's events once; providers that can stream (like
    /// [`OneharnessProvider`], via `oneharness --stream`) override it so events
    /// arrive — and an abort takes effect — mid-turn.
    ///
    /// # Errors
    /// [`Error::Provider`] if the command fails or returns malformed output.
    fn respond_streaming(
        &self,
        platform: &str,
        model: &str,
        skill: &SkillRef<'_>,
        messages: &[Message],
        session: Option<&str>,
        on_event: &mut dyn FnMut(&ToolEvent) -> ControlFlow<()>,
    ) -> Result<AssistantTurn> {
        let turn = self.respond(platform, model, skill, messages, session)?;
        for event in &turn.events {
            if on_event(event).is_break() {
                break;
            }
        }
        Ok(turn)
    }

    /// Like [`Provider::respond`], but with a tool mock/spy plan: the provider
    /// must enforce the plan's compiled ruleset on the turn's tool calls and
    /// return the observed-call records on the turn (`mock_calls`).
    ///
    /// The default implementation supports **no** mocking: a present plan is a
    /// loud error — a provider silently ignoring mocks would let a mocked suite
    /// pass vacuously — and an absent one delegates to [`Provider::respond`].
    /// [`CommandProvider`] and [`OneharnessProvider`] override this.
    ///
    /// # Errors
    /// [`Error::Provider`] if the command fails, returns malformed output, or a
    /// plan was given and this provider cannot enforce it.
    fn respond_with_mocks(
        &self,
        platform: &str,
        model: &str,
        skill: &SkillRef<'_>,
        messages: &[Message],
        session: Option<&str>,
        mocks: Option<&MockPlan<'_>>,
    ) -> Result<AssistantTurn> {
        if mocks.is_some() {
            return Err(Error::provider(
                "mocks",
                "this provider does not support tool mocking/spying; remove the `mocks` \
                 declarations or use the oneharness/command provider",
            ));
        }
        self.respond(platform, model, skill, messages, session)
    }

    /// Like [`Provider::respond_streaming`], with a tool mock/spy plan. Same
    /// contract as [`Provider::respond_with_mocks`]: the default supports no
    /// mocking and errs loudly on a present plan.
    ///
    /// # Errors
    /// As [`Provider::respond_with_mocks`].
    // One over clippy's arg limit; the signature is respond_streaming's plus
    // the mock plan, and a params struct would obscure the trait symmetry.
    #[allow(clippy::too_many_arguments)]
    fn respond_streaming_with_mocks(
        &self,
        platform: &str,
        model: &str,
        skill: &SkillRef<'_>,
        messages: &[Message],
        session: Option<&str>,
        mocks: Option<&MockPlan<'_>>,
        on_event: &mut dyn FnMut(&ToolEvent) -> ControlFlow<()>,
    ) -> Result<AssistantTurn> {
        if mocks.is_some() {
            return Err(Error::provider(
                "mocks",
                "this provider does not support tool mocking/spying; remove the `mocks` \
                 declarations or use the oneharness/command provider",
            ));
        }
        self.respond_streaming(platform, model, skill, messages, session, on_event)
    }

    /// Produce one simulated-user turn.
    ///
    /// # Errors
    /// [`Error::Provider`] if the command fails or returns malformed output.
    fn simulate_user(&self, model: &str, persona: &str, messages: &[Message]) -> Result<UserTurn>;

    /// Score a criterion against the conversation.
    ///
    /// # Errors
    /// [`Error::Provider`] if the command fails or returns malformed output.
    fn judge(
        &self,
        model: &str,
        query: &JudgeQuery<'_>,
        messages: &[Message],
    ) -> Result<JudgeVerdict>;

    /// True iff `respond` on `platform` will faithfully continue a prior
    /// session when given its `session_id`. The default is `false`; providers
    /// that support resume override this so the runner knows to thread the
    /// session id through.
    fn supports_resume(&self, _platform: &str) -> bool {
        false
    }
}

/// A [`Provider`] backed by an external command speaking the JSON protocol.
pub struct CommandProvider {
    argv: Vec<String>,
}

impl CommandProvider {
    /// Build a provider from an argv vector (program + args). The program is
    /// resolved on `PATH`.
    ///
    /// # Errors
    /// [`Error::Invalid`] if `argv` is empty.
    pub fn new(argv: Vec<String>) -> Result<Self> {
        if argv.is_empty() {
            return Err(Error::Invalid("provider command is empty".into()));
        }
        Ok(Self { argv })
    }

    /// Send one request and parse the single response object from stdout.
    fn call<T: for<'de> Deserialize<'de>>(
        &self,
        request: &ProviderRequest<'_>,
        op: &str,
    ) -> Result<T> {
        let payload = serde_json::to_vec(request).map_err(|e| {
            Error::provider(op.to_string(), format!("could not encode request: {e}"))
        })?;

        let mut child = Command::new(&self.argv[0])
            .args(&self.argv[1..])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| {
                Error::provider(
                    op.to_string(),
                    format!(
                        "could not run provider `{}`: {e}. Is it installed and on PATH?",
                        self.argv[0]
                    ),
                )
            })?;

        // Write the request, then close stdin so the child can finish. Writing
        // before reading stdout is safe here because responses are small.
        {
            let stdin = child
                .stdin
                .as_mut()
                .ok_or_else(|| Error::provider(op.to_string(), "could not open provider stdin"))?;
            stdin
                .write_all(&payload)
                .and_then(|()| stdin.write_all(b"\n"))
                .map_err(|e| {
                    Error::provider(op.to_string(), format!("could not write request: {e}"))
                })?;
        }

        let output = child.wait_with_output().map_err(|e| {
            Error::provider(op.to_string(), format!("provider did not complete: {e}"))
        })?;

        if !output.status.success() {
            let stderr = String::from_utf8_lossy(&output.stderr);
            return Err(Error::provider(
                op.to_string(),
                format!("provider exited with {}: {}", output.status, stderr.trim()),
            ));
        }

        let stdout = String::from_utf8_lossy(&output.stdout);
        let line = stdout.trim();
        if line.is_empty() {
            return Err(Error::provider(
                op.to_string(),
                "provider produced no output (expected one JSON response object)",
            ));
        }
        serde_json::from_str(line).map_err(|e| {
            Error::provider(
                op.to_string(),
                format!("provider response was not valid JSON for `{op}`: {e}; got: {line}"),
            )
        })
    }
}

impl CommandProvider {
    /// The shared `respond` path: build the request (with the optional mock
    /// block), call the command, and lift the payload onto a turn. A provider
    /// that was handed a plan but returned no `mock_calls` is a loud error —
    /// it silently ignored the mocks, which must never pass vacuously.
    fn respond_impl(
        &self,
        platform: &str,
        model: &str,
        skill: &SkillRef<'_>,
        messages: &[Message],
        session: Option<&str>,
        mocks: Option<&MockPlan<'_>>,
    ) -> Result<AssistantTurn> {
        let request = ProviderRequest::Respond {
            platform,
            model,
            skill: SkillPayload {
                name: skill.name,
                path: skill.dir,
                // A selection run supplies none; the key stays, so the
                // request's shape only ever grows.
                instructions: skill.instructions().unwrap_or_default(),
            },
            messages,
            session,
            mocks: mocks.map(|plan| MocksPayload { rules: plan.rules }),
            workspace: skill.workspace(),
        };
        let payload: RespondResponse = self.call(&request, "respond")?;
        if mocks.is_some() && payload.mock_calls.is_none() {
            return Err(Error::provider(
                "respond",
                "the provider ignored the request's `mocks` block (no `mock_calls` in its \
                 response); it does not support tool mocking/spying",
            ));
        }
        Ok(AssistantTurn {
            message: payload.message,
            done: payload.done,
            usage: payload.usage,
            session_id: payload.session_id,
            events: payload.events.unwrap_or_default(),
            mock_calls: payload.mock_calls,
            skills_invoked: payload.skills_invoked,
            // The JSON-lines protocol has no history channel; a custom provider
            // that wants review-ability records it out of band.
            history_command: None,
        })
    }
}

impl Provider for CommandProvider {
    fn respond(
        &self,
        platform: &str,
        model: &str,
        skill: &SkillRef<'_>,
        messages: &[Message],
        session: Option<&str>,
    ) -> Result<AssistantTurn> {
        self.respond_impl(platform, model, skill, messages, session, None)
    }

    fn respond_with_mocks(
        &self,
        platform: &str,
        model: &str,
        skill: &SkillRef<'_>,
        messages: &[Message],
        session: Option<&str>,
        mocks: Option<&MockPlan<'_>>,
    ) -> Result<AssistantTurn> {
        self.respond_impl(platform, model, skill, messages, session, mocks)
    }

    // One over clippy's arg limit; the signature is respond_streaming's plus
    // the mock plan, and a params struct would obscure the trait symmetry.
    #[allow(clippy::too_many_arguments)]
    fn respond_streaming_with_mocks(
        &self,
        platform: &str,
        model: &str,
        skill: &SkillRef<'_>,
        messages: &[Message],
        session: Option<&str>,
        mocks: Option<&MockPlan<'_>>,
        on_event: &mut dyn FnMut(&ToolEvent) -> ControlFlow<()>,
    ) -> Result<AssistantTurn> {
        // The command protocol is buffered (one request/response per op), so
        // stream by replaying the finished turn's events, exactly like the
        // trait's mock-less default.
        let turn = self.respond_impl(platform, model, skill, messages, session, mocks)?;
        for event in &turn.events {
            if on_event(event).is_break() {
                break;
            }
        }
        Ok(turn)
    }

    fn simulate_user(&self, model: &str, persona: &str, messages: &[Message]) -> Result<UserTurn> {
        let request = ProviderRequest::User {
            model,
            persona,
            messages,
        };
        let payload: UserResponse = self.call(&request, "user")?;
        Ok(UserTurn {
            message: payload.message,
            stop: payload.stop,
            usage: payload.usage,
        })
    }

    fn judge(
        &self,
        model: &str,
        query: &JudgeQuery<'_>,
        messages: &[Message],
    ) -> Result<JudgeVerdict> {
        let (min, max) = match query.scale {
            Some((lo, hi)) => (Some(lo), Some(hi)),
            None => (None, None),
        };
        let request = ProviderRequest::Judge {
            model,
            kind: query.kind,
            criterion: query.criterion,
            min,
            max,
            messages,
        };
        let payload: JudgeResponse = self.call(&request, "judge")?;
        Ok(JudgeVerdict {
            value: payload.value,
            reason: payload.reason,
            usage: payload.usage,
        })
    }
}

/// The default [`Provider`]: runs each prompt on a harness through the
/// `oneharness` CLI (targets **v0.37.0**, the line both SDKs bundle and
/// `scripts/install-oneharness.sh` installs).
///
/// Two things about that line shape the argv below. `oneharness run` prints a
/// human-readable report unless a JSON format is asked for, so every buffered
/// call passes `--compact` (which selects compact JSON on its own); the
/// streaming call passes `--stream --format json`, naming the NDJSON protocol it
/// parses rather than relying on the stream's default format, which oneharness
/// is moving to readable text. And its registry reports `supports_resume` for every harness,
/// which is what [`supports_resume`] mirrors.
///
/// Wires seven real oneharness features:
///
/// * `--system <skill instructions>` — the skill becomes a *real* system prompt
///   on the underlying harness (e.g. `--append-system-prompt` for claude-code),
///   instead of being inlined into the user message.
/// * `--cwd <copy>` and no `--system` — a selection case (`workspace:` in the
///   case) runs the harness in a private copy of the workspace, so it finds
///   the AGENTS.md and skills the way it does in any project, and each
///   result's `skills_invoked` is what the `invoked` eval is scored from.
///   skilltest holds no rule for where a harness keeps skills or how an
///   invocation looks in its transcript.
/// * `--resume <session>` — multi-turn `respond` calls thread the previous
///   `session_id` so the harness sees a continuing conversation (and keeps its
///   tool state, files, etc.) instead of being re-prompted with a stringified
///   transcript. Used for harnesses that report `supports_resume` in the
///   registry — every harness on v0.37 (see [`supports_resume`]). A harness
///   that reports no `session_id` still falls back to the inline-transcript
///   path, because there is no handle to continue from.
/// * `--events` — normalized tool events (`{kind, name, input, output, index}`)
///   lifted from each harness's transcript, so consumers can analyze *what the
///   skill did*, not just its final text. Attached to the assistant turn.
/// * Normalized `usage` (`input_tokens`, `output_tokens`, `cost_usd`) — surfaced
///   on every turn so cross-model cost reporting is portable.
/// * Normalized `failure_kind` (`auth`, `rate_limit`, `model_not_found`, …) —
///   classified provider errors so the CLI can distinguish a broken environment
///   from a broken skill.
/// * `--history --history-dir <dir> --history-name <name>` — each *skill* run is
///   recorded to a centralized history directory shared across every skilltest
///   invocation, so past runs can be reviewed with `oneharness history`. The
///   run's `history_file` is echoed back; the provider turns it into a
///   ready-to-run `oneharness history show …` command on the assistant turn. The
///   judge and simulated-user calls are deliberately never recorded.
///
/// Inside a confidentiality domain a run is sealed and prints classification
/// only; the provider reads it back from the domain's audited
/// history, so every feature above works on a sealed run too.
///
/// Note on approval mode: responder calls pass **no `--mode`** flag, so
/// oneharness applies its own default (v0.3.0+ normalized approval modes). Users
/// who need a different mode — e.g. `bypass` to let the skill take every action
/// without prompting — configure it through oneharness's own config
/// (`ONEHARNESS_MODE` / its config file), keeping approval policy in one place.
///
/// Evaluators use independent oneharness role configurations. Absent blocks
/// retain `judge_harness` behavior; an absent simulated-user block inherits the
/// judge role. Config resolution computes only explicit higher-layer shorthand
/// overrides, leaving omitted role defaults to oneharness.
pub struct OneharnessProvider {
    judge_role: Option<crate::config::OneharnessRoleConfig>,
    user_role: Option<crate::config::OneharnessRoleConfig>,
    evaluator_overrides: Box<crate::config::EvaluatorOverrides>,
    bin: String,
    judge_harness: String,
    timeout_secs: u64,
    /// Record skill runs to oneharness history when true.
    history: bool,
    /// The centralized directory history is written to (`--history-dir`).
    history_dir: PathBuf,
    /// Whether skilltest runs inside a confidentiality domain
    /// (`ONEHARNESS_DOMAIN`, which `oneharness domain exec` sets): each run
    /// then names a private `--history-pointer-file`, so a sealed run's
    /// history id is known and its reply can be read back.
    in_domain: bool,
}

/// The subset of the `oneharness run` JSON envelope we consume.
#[derive(Deserialize)]
struct OhEnvelope {
    results: Vec<OhResult>,
    /// Absolute path of the JSONL session file oneharness recorded this run to
    /// (its `--history` output). It lives on the run **report**, alongside
    /// `results` — not per result; `null`/absent when history was off or the
    /// oneharness build predates the feature. Its presence is how the provider
    /// knows a reviewable session exists before offering a `history show`
    /// command.
    #[serde(default)]
    history_file: Option<String>,
}

#[derive(Deserialize)]
struct OhResult {
    #[serde(default)]
    structured: Option<serde_json::Value>,
    #[serde(default)]
    schema_valid: Option<bool>,
    #[serde(deserialize_with = "oh_status")]
    status: OhStatus,
    #[serde(default)]
    text: Option<String>,
    /// Raw harness stdout. oneharness's `text` extraction is best-effort and may
    /// be null when a harness's output shape defeats it, with stdout as the
    /// documented fallback; we honor that rather than hard-failing. No harness in
    /// the live matrix relies on it today (OpenCode's JSONL — the case that
    /// motivated this — is extracted natively as of oneharness v0.2.37), but the
    /// contract holds for any harness, so the fallback stays as defense-in-depth.
    #[serde(default)]
    stdout: String,
    #[serde(default)]
    stderr: String,
    #[serde(default)]
    error: Option<String>,
    #[serde(default)]
    session_id: Option<String>,
    #[serde(default)]
    usage: Option<Usage>,
    /// Normalized tool events oneharness lifted from the harness transcript (its
    /// `--events` output); `null`/absent when the harness exposes none.
    #[serde(default)]
    events: Option<Vec<OhEvent>>,
    // llmlint: ignore-block[contracts_have_one_source_or_a_drift_gate] oneharness publishes no machine-readable form of its result contract (no `schema` command or file ships with the binary), so there is nothing to generate this field from or diff it against. It fails closed instead: a result without it reads as `null`, which an `invoked` eval reports as a provider error naming the platform, never as a pass or a fail. The pin gate (crates/skilltest-cli-e2e/tests/pins.rs) fixes which oneharness release this describes, and that release's own binary answers it in `just test-oneharness` (CI's e2e-claude workflow), which the gate leaves out because it deliberately requires no oneharness binary.
    /// The skills the run's transcript shows the agent invoked, each by the
    /// `name` its `SKILL.md` declares; `null`/absent when oneharness read no
    /// transcript or recognizes no skill-invocation shape for the harness.
    /// Read as reported: which harnesses report it, and how a skill is
    /// recognized, is oneharness's knowledge alone.
    #[serde(default)]
    skills_invoked: Option<Vec<String>>,
    // llmlint: ignore-end[contracts_have_one_source_or_a_drift_gate]
    #[serde(default, deserialize_with = "oh_failure_kind")]
    failure_kind: Option<ProviderErrorKind>,
    // llmlint: ignore-block[contracts_have_one_source_or_a_drift_gate] oneharness publishes no machine-readable form of its result contract, so there is nothing to generate this field from or diff it against. It fails closed instead: a sealed result is read back from the domain's history or the case fails naming why, never passed on an empty reply. The pin gate (crates/skilltest-cli-e2e/tests/pins.rs) fixes the release this describes, and that release's binary writes it in `just test-oneharness`'s sealed_domain.rs.
    /// The confidentiality domain a sealed run ran in. A sealed result carries
    /// classification only (no `text`, `structured`, `session_id`, or event
    /// content); its presence is how the provider knows to read the run back
    /// from the domain's history ([`OneharnessProvider::unseal`]).
    #[serde(default)]
    domain: Option<String>,
    // llmlint: ignore-end[contracts_have_one_source_or_a_drift_gate]
}

// llmlint: ignore-block[contracts_have_one_source_or_a_drift_gate] oneharness publishes no machine-readable form of its result contract (its `Status` enum lives in its own repository and no `schema` command or file ships with the binary), so there is nothing to generate from or diff against. The copy fails closed instead: a status outside it is refused with an error naming the field and the release to install, the pin gate (crates/skilltest-cli-e2e/tests/pins.rs) fixes which oneharness release the set describes, and tests/fixtures/oneharness/results holds what that release wrote for each value.
/// The terminal `status` of one oneharness result: every value oneharness
/// reports today (its kebab-case `Status`). Anything else is refused at
/// deserialization, so a result skilltest cannot interpret is never read as
/// a failure of some unknown sort.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum OhStatus {
    Ok,
    Nonzero,
    Timeout,
    Cancelled,
    SpawnError,
    Skipped,
    Planned,
}

impl OhStatus {
    const ALL: [Self; 7] = [
        Self::Ok,
        Self::Nonzero,
        Self::Timeout,
        Self::Cancelled,
        Self::SpawnError,
        Self::Skipped,
        Self::Planned,
    ];

    fn as_str(self) -> &'static str {
        match self {
            Self::Ok => "ok",
            Self::Nonzero => "nonzero",
            Self::Timeout => "timeout",
            Self::Cancelled => "cancelled",
            Self::SpawnError => "spawn-error",
            Self::Skipped => "skipped",
            Self::Planned => "planned",
        }
    }
}
// llmlint: ignore-end[contracts_have_one_source_or_a_drift_gate]

impl std::fmt::Display for OhStatus {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Deserialize a result's `status`, naming the field in the refusal: serde's
/// own unknown-variant error says which value was wrong but not where.
fn oh_status<'de, D: serde::Deserializer<'de>>(de: D) -> std::result::Result<OhStatus, D::Error> {
    let raw = String::deserialize(de)?;
    OhStatus::ALL
        .into_iter()
        .find(|status| status.as_str() == raw)
        .ok_or_else(|| {
            let known: Vec<&str> = OhStatus::ALL.into_iter().map(OhStatus::as_str).collect();
            serde::de::Error::custom(format!(
                "result field `status` is `{raw}`, which is not a status this skilltest \
                 understands (expected one of: {}); install the oneharness release it targets",
                known.join(", ")
            ))
        })
}

/// Deserialize a result's `failure_kind` into its category; an absent, null
/// or empty label is no classification, and an unrecognized one is
/// [`ProviderErrorKind::Other`].
fn oh_failure_kind<'de, D: serde::Deserializer<'de>>(
    de: D,
) -> std::result::Result<Option<ProviderErrorKind>, D::Error> {
    Ok(Option::<String>::deserialize(de)?
        .filter(|raw| !raw.is_empty())
        .map(|raw| ProviderErrorKind::classify(&raw)))
}

/// Parameters for one `oneharness run` invocation.
struct RunArgs<'a> {
    schema: Option<&'a Path>,
    role: Option<&'a crate::config::OneharnessRoleConfig>,
    evaluator: Option<&'a crate::config::EvaluatorSettings>,
    harness: &'a str,
    model: &'a str,
    prompt: &'a str,
    /// Becomes `--system <text>`; only set on `respond` so the skill is the
    /// system prompt rather than inlined into the user turn.
    system: Option<&'a str>,
    /// Becomes `--cwd <dir>`; only set on a selection case's `respond`, so the
    /// harness runs in the case's workspace copy and discovers the AGENTS.md
    /// and skills there itself.
    cwd: Option<&'a str>,
    /// Becomes `--resume <id>`; only set when the runner wants to continue a
    /// prior harness session.
    resume: Option<&'a str>,
    /// Becomes `--mock-rules <file>` (when the plan carries rules) plus
    /// `--spy-file <file>` (always, so every tool call is recorded); only set
    /// on `respond` — the judge and simulated user are never mocked.
    mocks: Option<&'a MockPlan<'a>>,
    /// Becomes `--history --history-dir <dir> --history-name <name>`; only set
    /// on `respond` so the skill run is recorded to the centralized history — the
    /// judge and simulated user are deliberately never recorded.
    history: Option<HistoryArgs<'a>>,
}

/// The history-recording flags for one skill `oneharness run`.
struct HistoryArgs<'a> {
    /// The centralized directory history is written to (`--history-dir`).
    dir: &'a Path,
    /// A stable, review-friendly session name (`--history-name`) the provider
    /// also embeds in the `history show` command it surfaces.
    name: &'a str,
}

impl<'a> RunArgs<'a> {
    /// The common mock-less, history-less shape (judge / simulated-user calls).
    fn plain(harness: &'a str, model: &'a str, prompt: &'a str) -> Self {
        RunArgs {
            schema: None,
            role: None,
            evaluator: None,
            harness,
            model,
            prompt,
            system: None,
            cwd: None,
            resume: None,
            mocks: None,
            history: None,
        }
    }
}

/// What we get back from one `oneharness run`.
struct RunOutcome {
    structured: Option<serde_json::Value>,
    schema_valid: Option<bool>,
    text: String,
    session_id: Option<String>,
    usage: Option<Usage>,
    events: Vec<ToolEvent>,
    /// The result's `skills_invoked`, as oneharness reported it.
    skills_invoked: Option<Vec<String>>,
    /// The spy-log records (present iff the run had a mock plan; empty when
    /// the hook observed no tool calls).
    mock_calls: Option<Vec<MockCall>>,
    /// The absolute path oneharness recorded this run's history to, when history
    /// was on and the run was recorded; `None` otherwise.
    history_file: Option<String>,
    /// The sealed history record this outcome was read back from, when the run
    /// was sealed in a confidentiality domain.
    sealed: Option<SealedRecord>,
}

/// A uniquely owned schema file, retained while oneharness executes its retries.
struct SchemaFile {
    path: PathBuf,
}
impl SchemaFile {
    fn prepare(kind: JudgeKind) -> Result<Self> {
        use std::fs::OpenOptions;
        let path = std::env::temp_dir().join(format!(
            "skilltest-schema-{}-{}.json",
            std::process::id(),
            curl_config_nonce()
        ));
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&path)
            .map_err(|e| {
                Error::provider(
                    "oneharness:judge",
                    format!("could not create verdict schema: {e}"),
                )
            })?;
        let owned = Self { path };
        file.write_all(verdict_schema(kind).to_string().as_bytes())
            .map_err(|e| {
                Error::provider(
                    "oneharness:judge",
                    format!("could not write verdict schema: {e}"),
                )
            })?;
        Ok(owned)
    }
}
impl Drop for SchemaFile {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.path);
    }
}

/// The per-run temp files a mock plan needs: the rules JSON `--mock-rules`
/// reads and the JSONL path `--spy-file` appends to. The directory is removed
/// on drop, so every exit path (including errors) cleans up.
struct MockFiles {
    dir: std::path::PathBuf,
    rules: Option<std::path::PathBuf>,
    spy: std::path::PathBuf,
}

impl MockFiles {
    /// Write the plan's compiled ruleset into a fresh private temp dir.
    fn prepare(plan: &MockPlan<'_>) -> Result<MockFiles> {
        let dir = std::env::temp_dir().join(format!(
            "skilltest-mocks-{}-{}",
            std::process::id(),
            curl_config_nonce()
        ));
        std::fs::create_dir_all(&dir).map_err(|e| {
            Error::provider("oneharness", format!("could not create mock temp dir: {e}"))
        })?;
        let rules = match plan.rules {
            Some(rules) => {
                let path = dir.join("rules.json");
                std::fs::write(&path, rules.to_string()).map_err(|e| {
                    Error::provider("oneharness", format!("could not write mock rules: {e}"))
                })?;
                Some(path)
            }
            None => None,
        };
        Ok(MockFiles {
            spy: dir.join("spy.jsonl"),
            rules,
            dir,
        })
    }

    /// Parse the spy log the run left behind. A missing file means the hook
    /// never fired (the turn made no tool calls) — an empty record set, not an
    /// error; a malformed line is loud (see [`parse_spy_log`]).
    fn records(&self) -> Result<Vec<MockCall>> {
        match std::fs::read_to_string(&self.spy) {
            Ok(text) => parse_spy_log(&text),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Vec::new()),
            Err(e) => Err(Error::provider(
                "oneharness",
                format!("could not read spy log `{}`: {e}", self.spy.display()),
            )),
        }
    }
}

impl Drop for MockFiles {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

/// Choose the harness's reply text: oneharness's extracted `text` when non-empty,
/// otherwise its raw stdout. oneharness extracts `text` on a best-effort basis
/// and, per its contract, may leave it null when a harness's output shape defeats
/// extraction — the reply still survives in stdout. (OpenCode's JSONL once hit
/// this; oneharness v0.2.37 extracts it natively, so the fallback is now
/// defense-in-depth.) Returns `None` only when both are empty, the one case that
/// is a genuine "the harness said nothing" error.
fn select_reply_text(text: Option<String>, stdout: &str) -> Option<String> {
    text.filter(|t| !t.trim().is_empty())
        .or_else(|| (!stdout.trim().is_empty()).then(|| stdout.to_string()))
}

/// Build the provider error for a non-`ok` oneharness result, classifying it
/// structurally. oneharness's `failure_kind` (`auth`/`rate_limit`/… , set on
/// classified failures) wins; absent that, a terminal `status` skilltest
/// recognizes — today `timeout` — still yields a category, so a deadline is
/// [`ProviderErrorKind::Timeout`] rather than an unclassified error whose only
/// signal is the word "timeout" in the message.
fn oh_failure(
    context: String,
    message: String,
    failure_kind: Option<ProviderErrorKind>,
    status: OhStatus,
) -> Error {
    let inferred = match status {
        OhStatus::Timeout => Some(ProviderErrorKind::Timeout),
        _ => None,
    };
    match failure_kind.or(inferred) {
        Some(kind) => Error::provider_classified(context, message, kind),
        None => Error::provider(context, message),
    }
}

/// One entry of a oneharness result's `events` (and the payload of a stream
/// `event` line). oneharness leaves `kind` open — beside the two tool kinds it
/// reports the agent's own `message` and `reasoning` text, and may add more —
/// so it is read as the string it is and narrowed by
/// [`OhEvent::into_tool_event`].
// llmlint: ignore-block[contracts_have_one_source_or_a_drift_gate] oneharness publishes no machine-readable form of its event contract (no `schema` command or file ships with the binary), so there is nothing to generate these fields from or diff them against. The read is tolerant where oneharness is open — an unknown `kind` is dropped, an absent field defaults — and the tool kinds it narrows to are skilltest's own closed set. The pin gate (crates/skilltest-cli-e2e/tests/pins.rs) fixes which oneharness release this describes, and that release's own binary emits the events this parses in `just test-oneharness` (CI's e2e-claude workflow), which the gate leaves out because it deliberately requires no oneharness binary.
#[derive(Deserialize)]
struct OhEvent {
    kind: String,
    #[serde(default)]
    name: Option<String>,
    #[serde(default)]
    input: Option<serde_json::Value>,
    #[serde(default)]
    output: Option<String>,
    #[serde(default)]
    index: usize,
}
// llmlint: ignore-end[contracts_have_one_source_or_a_drift_gate]

impl OhEvent {
    /// The tool event this is, or `None` for one of oneharness's non-tool
    /// kinds. Only tool activity is surfaced on a turn or streamed, so a
    /// consumer never mistakes prose for an action. The surviving events keep
    /// oneharness's `index`, which numbers the dropped kinds too, so it stays
    /// ordered but need not be contiguous.
    fn into_tool_event(self) -> Option<ToolEvent> {
        Some(ToolEvent {
            kind: ToolEventKind::parse(&self.kind)?,
            name: self.name,
            input: self.input,
            output: self.output,
            index: self.index,
        })
    }
}

fn tool_activity(events: Option<Vec<OhEvent>>) -> Vec<ToolEvent> {
    events
        .unwrap_or_default()
        .into_iter()
        .filter_map(OhEvent::into_tool_event)
        .collect()
}

/// A sealed run's history record: the domain it ran in and the history id
/// oneharness sealed its transcript under. Both are classification, never
/// content, so they may appear in skilltest's report.
struct SealedRecord {
    domain: String,
    history_id: String,
}

impl SealedRecord {
    /// The audited in-domain read that replays this run.
    fn view_command(&self, bin: &str) -> String {
        format!(
            "{} history show --domain {} {}",
            shell_quote(bin),
            shell_quote(&self.domain),
            shell_quote(&self.history_id),
        )
    }
}

/// The private `--history-pointer-file` one run is handed inside a
/// confidentiality domain. oneharness appends one line per harness run it
/// begins, naming the run's history id; a sealed report itself names none.
/// The file sits in the temp directory, which `oneharness domain exec` places
/// inside the domain's live area, and is removed on drop.
struct PointerFile {
    path: PathBuf,
}

impl PointerFile {
    fn new() -> Self {
        Self {
            path: std::env::temp_dir().join(format!(
                "skilltest-pointer-{}-{}.jsonl",
                std::process::id(),
                curl_config_nonce()
            )),
        }
    }

    /// The history id of the last run the pointer file names in `domain`, or
    /// `None` when it names none (the file was never written).
    fn history_id(&self, domain: &str) -> Result<Option<String>> {
        let text = match std::fs::read_to_string(&self.path) {
            Ok(text) => text,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(e) => {
                return Err(Error::provider(
                    "oneharness",
                    format!(
                        "could not read the history pointer file `{}`: {e}",
                        self.path.display()
                    ),
                ))
            }
        };
        let mut last = None;
        for line in text.lines().filter(|line| !line.trim().is_empty()) {
            let pointer: OhPointer = serde_json::from_str(line).map_err(|e| {
                Error::provider(
                    "oneharness",
                    format!("could not parse a oneharness history pointer line: {e}"),
                )
            })?;
            if pointer.domain.as_deref() == Some(domain) {
                last = Some(pointer.history_id);
            }
        }
        Ok(last)
    }
}

impl Drop for PointerFile {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.path);
    }
}

/// The subset of a oneharness history pointer line skilltest consumes.
// llmlint: ignore-block[contracts_have_one_source_or_a_drift_gate] oneharness publishes no machine-readable form of its pointer-line contract, so there is nothing to generate these fields from or diff them against. The read fails closed: a line missing `history_id` is refused, and a sealed run whose id is not found fails the case naming the cause. The real binary writes these lines in the sealed journey of crates/skilltest-oneharness-e2e/tests/sealed_domain.rs, at the release the pin gate fixes.
#[derive(Deserialize)]
struct OhPointer {
    #[serde(default)]
    domain: Option<String>,
    history_id: String,
}

/// One line of a sealed session as `oneharness history show --domain` prints
/// it. Only the run's terminal line is consumed: `run-outcome` carries the full
/// run report (the same shape `oneharness run --format json` prints for an
/// unsealed run), and `error` the failure that ended the run instead. A
/// terminal line missing its payload is refused; every other line type is
/// skipped.
#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "kebab-case")]
enum SealedLine {
    RunOutcome {
        report: serde_json::Value,
    },
    Error {
        error: String,
    },
    #[serde(other)]
    Other,
}
// llmlint: ignore-end[contracts_have_one_source_or_a_drift_gate]

impl OneharnessProvider {
    /// Build a provider from its configuration. The history directory is
    /// resolved once here: the configured `history_dir` if set, otherwise the
    /// centralized [`default_history_dir`] shared across skilltest invocations.
    #[must_use]
    pub fn new(config: &OneharnessConfig) -> Self {
        Self {
            judge_role: config.judge.clone(),
            user_role: config
                .simulated_user
                .clone()
                .or_else(|| config.judge.clone()),
            evaluator_overrides: config.evaluator_overrides.clone(),
            bin: config.bin.clone(),
            judge_harness: config.judge_harness.clone(),
            timeout_secs: config.timeout_secs,
            history: config.history,
            history_dir: config
                .history_dir
                .as_ref()
                .map_or_else(default_history_dir, PathBuf::from),
            in_domain: std::env::var_os("ONEHARNESS_DOMAIN").is_some_and(|d| !d.is_empty()),
        }
    }

    /// The history session name for a skill run, or `None` when recording is
    /// disabled. Stable across a case's turns (it seeds off the opening user
    /// prompt plus the platform/model), so every turn of one run lands in the
    /// same reviewable session and one `history show` command covers the run.
    fn history_name(&self, platform: &str, model: &str, messages: &[Message]) -> Option<String> {
        self.history
            .then(|| history_session_name(platform, model, messages))
    }

    /// Turn a finished run into a reviewable command, given the history name it
    /// was recorded under. Returns `None` unless recording was on *and*
    /// oneharness confirmed it wrote the session (`history_file`), so we never
    /// surface a command that would resolve to nothing.
    fn history_command(&self, name: Option<&str>, outcome: &RunOutcome) -> Option<String> {
        // A sealed run is always recorded, under its domain, whatever `history`
        // says; it is reviewed from inside that domain.
        if let Some(sealed) = &outcome.sealed {
            return Some(sealed.view_command(&self.bin));
        }
        match (name, &outcome.history_file) {
            (Some(name), Some(_)) => Some(history_view_command(&self.bin, &self.history_dir, name)),
            _ => None,
        }
    }

    /// A private pointer file for one run, when skilltest runs inside a
    /// confidentiality domain; `None` (and no `--history-pointer-file`)
    /// otherwise, so an unsealed run's argv is unchanged.
    fn pointer_file(&self, cmd: &mut Command) -> Option<PointerFile> {
        self.in_domain.then(|| {
            let pointer = PointerFile::new();
            cmd.arg("--history-pointer-file").arg(&pointer.path);
            pointer
        })
    }

    /// Read a sealed run back from inside its domain.
    ///
    /// A run sealed in a confidentiality domain prints classification only: no
    /// reply text, structured verdict, session id or event content. oneharness
    /// keeps the full run report in the domain's encrypted history, and its
    /// audited `oneharness history show --domain <domain> <history id>` prints
    /// it on its own stdout. skilltest runs that read as a child process inside
    /// the same domain, so the reply never leaves it, and parses the run's
    /// `run-outcome` line as the report an unsealed run prints. An unsealed
    /// envelope is returned unchanged. A sealed run that cannot be read back is
    /// an error naming the cause, never an empty reply.
    fn unseal(
        &self,
        envelope: OhEnvelope,
        pointer: Option<&PointerFile>,
        args: &RunArgs<'_>,
    ) -> Result<(OhEnvelope, Option<SealedRecord>)> {
        let Some(domain) = envelope.results.iter().find_map(|r| r.domain.clone()) else {
            return Ok((envelope, None));
        };
        let context = format!("oneharness:{}", args.harness);
        let Some(history_id) = pointer
            .map(|pointer| pointer.history_id(&domain))
            .transpose()?
            .flatten()
        else {
            // A run refused before any harness began (a `billing` or `sandbox`
            // refusal) has no history to read; its classified failure is
            // reported as it stands.
            if envelope.results.iter().all(|r| r.status != OhStatus::Ok) {
                return Ok((envelope, None));
            }
            return Err(Error::provider(
                context,
                format!(
                    "the run was sealed in confidentiality domain `{domain}`, so its report \
                     carries no reply, and oneharness named no history id to read it back \
                     from; run skilltest inside the domain with `oneharness domain exec \
                     {domain} -- skilltest run …`"
                ),
            ));
        };
        let sealed = SealedRecord { domain, history_id };
        let unreadable = |why: String| {
            Error::provider(
                context.clone(),
                format!(
                    "could not read sealed run `{}` back from confidentiality domain `{}`'s \
                     history: {why}",
                    sealed.history_id, sealed.domain
                ),
            )
        };
        let mut cmd = Command::new(&self.bin);
        cmd.args([
            "history",
            "show",
            "--domain",
            &sealed.domain,
            &sealed.history_id,
        ]);
        // The read loads the domain's declaration from the same configuration
        // the run did.
        if let Some(role) = args.role {
            if let Some(config) = &role.config {
                cmd.args(["--config", config]);
            }
            let mut tokens = role.args.iter().take_while(|token| token.as_str() != "--");
            while let Some(token) = tokens.next() {
                if token == "--config" || token == "--no-config" {
                    cmd.arg(token);
                    if token == "--config" {
                        cmd.args(tokens.next());
                    }
                } else if token.starts_with("--config=") {
                    cmd.arg(token);
                }
            }
        }
        let output = cmd
            .stdin(Stdio::null())
            .output()
            .map_err(|e| unreadable(format!("could not run `{}`: {e}", self.bin)))?;
        if !output.status.success() {
            return Err(unreadable(format!(
                "`oneharness history show --domain` exited with {}; {}",
                output.status,
                String::from_utf8_lossy(&output.stderr).trim()
            )));
        }
        let stdout = String::from_utf8(output.stdout)
            .map_err(|e| unreadable(format!("its history is not UTF-8: {e}")))?;
        let mut outcome = None;
        for line in stdout.lines().filter(|line| !line.trim().is_empty()) {
            let line: SealedLine = serde_json::from_str(line).map_err(|e| {
                unreadable(format!("a history line is not a well-formed record: {e}"))
            })?;
            match line {
                SealedLine::RunOutcome { report } => outcome = Some(Ok(report)),
                SealedLine::Error { error } => outcome = Some(Err(error)),
                SealedLine::Other => {}
            }
        }
        match outcome {
            Some(Ok(report)) => {
                let full: OhEnvelope = serde_json::from_value(report)
                    .map_err(|e| unreadable(format!("its run report could not be parsed: {e}")))?;
                Ok((full, Some(sealed)))
            }
            Some(Err(error)) => Err(Error::provider(
                context,
                format!(
                    "sealed run `{}` in confidentiality domain `{}` failed: {error}",
                    sealed.history_id, sealed.domain
                ),
            )),
            None => Err(unreadable("its history holds no run outcome".to_string())),
        }
    }

    /// Run one prompt on `harness` and return the normalized text plus the
    /// session id and usage (when oneharness lifted them from the harness's
    /// output).
    fn run(&self, args: &RunArgs<'_>) -> Result<RunOutcome> {
        let timeout = self.timeout_secs.to_string();
        let mut cmd = Command::new(&self.bin);
        // Intentionally no `--output-format` override: oneharness already requests
        // each harness's *default* format (json for claude-code/opencode,
        // stream-json for cursor, text for codex/goose/qwen/crush/copilot) and
        // extracts the reply accordingly. Forcing `json` everywhere broke the
        // text-native harnesses — oneharness would json-extract their plain-text
        // reply and find nothing ("harness produced no extractable text").
        //
        // `--events` asks oneharness to surface normalized tool events. It is safe
        // for text extraction: oneharness only upgrades a harness whose default
        // format carries no tool transcript to its events-capable format
        // (claude→stream-json, codex→exec --json, qwen→stream-json) and still
        // extracts the reply from it; harnesses whose default already carries a
        // transcript (opencode, cursor) or expose none (goose/crush/copilot) are
        // left on their default. So the reply keeps working everywhere and
        // `events` is populated wherever the harness can express it.
        //
        // No `--mode`: oneharness applies its own default approval mode; users
        // tune it (e.g. `bypass`) via oneharness config, not from here.
        cmd.args(["run", "--compact", "--events", "--prompt-file", "-"]);
        let mut tail = &[][..];
        if !args.role.is_some_and(|role| {
            role.args
                .iter()
                .take_while(|token| token.as_str() != "--")
                .any(|token| token == "--no-stream")
        }) {
            cmd.arg("--no-stream");
        }
        if let Some(role) = args.role {
            if let Some(config) = &role.config {
                cmd.args(["--config", config]);
            }
            let boundary = role
                .args
                .iter()
                .position(|token| token == "--")
                .unwrap_or(role.args.len());
            tail = &role.args[boundary..];
            let overrides = args.evaluator;
            let mut index = 0;
            while index < boundary {
                let token = &role.args[index];
                let flag = token
                    .split_once('=')
                    .map_or(token.as_str(), |(flag, _)| flag);
                let overridden = overrides.is_some_and(|settings| match flag {
                    "--harness" => settings.harness.is_some(),
                    "--model" => settings.model.is_some(),
                    "--timeout" => settings.timeout.is_some(),
                    _ => false,
                });
                if overridden {
                    index += if token.contains('=') { 1 } else { 2 };
                } else {
                    cmd.arg(token);
                    index += 1;
                }
            }
            if let Some(settings) = overrides {
                if let Some(harness) = &settings.harness {
                    cmd.args(["--harness", harness]);
                }
                if let Some(model) = &settings.model {
                    if !model.is_empty() {
                        cmd.args(["--model", model]);
                    }
                }
                if let Some(timeout) = settings.timeout {
                    cmd.args(["--timeout", &timeout.to_string()]);
                }
            }
        } else {
            cmd.args(["--harness", args.harness, "--timeout", &timeout]);
            if !args.model.is_empty() {
                cmd.args(["--model", args.model]);
            }
        }
        if let Some(schema) = args.schema {
            cmd.arg("--schema").arg(schema);
        }
        if let Some(system) = args.system {
            cmd.args(["--system", system]);
        }
        if let Some(cwd) = args.cwd {
            cmd.args(["--cwd", cwd]);
        }
        if let Some(resume) = args.resume {
            cmd.args(["--resume", resume]);
        }
        // Skill runs are recorded to the centralized history so past runs are
        // reviewable; the judge/simulated-user calls carry no history args.
        push_history_args(&mut cmd, args.history.as_ref());
        // A mock plan rides oneharness's ephemeral per-run delivery: the
        // compiled ruleset via `--mock-rules`, and always a `--spy-file` so
        // every observed call (mocked or allowed) is recorded.
        let mock_files = args.mocks.map(MockFiles::prepare).transpose()?;
        if let Some(files) = &mock_files {
            if let Some(rules) = &files.rules {
                cmd.arg("--mock-rules");
                cmd.arg(rules);
            }
            cmd.arg("--spy-file");
            cmd.arg(&files.spy);
        }
        let pointer = self.pointer_file(&mut cmd);

        cmd.args(tail);

        let mut child = cmd
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| {
                Error::provider(
                    "oneharness",
                    format!(
                        "could not run `{}`: {e}. Is oneharness installed and on PATH?",
                        self.bin
                    ),
                )
            })?;

        child
            .stdin
            .as_mut()
            .ok_or_else(|| Error::provider("oneharness", "could not open oneharness stdin"))?
            .write_all(args.prompt.as_bytes())
            .map_err(|e| Error::provider("oneharness", format!("could not write prompt: {e}")))?;

        let output = child.wait_with_output().map_err(|e| {
            Error::provider("oneharness", format!("oneharness did not complete: {e}"))
        })?;

        let stdout = String::from_utf8_lossy(&output.stdout);
        let envelope: OhEnvelope = serde_json::from_str(stdout.trim()).map_err(|e| {
            Error::provider(
                "oneharness",
                format!(
                    "could not parse oneharness output: {e}; stderr: {}",
                    String::from_utf8_lossy(&output.stderr).trim()
                ),
            )
        })?;
        let (envelope, sealed) = self.unseal(envelope, pointer.as_ref(), args)?;

        // `history_file` is on the run report, not per result — capture it
        // before consuming `results`.
        let history_file = envelope.history_file;
        let mut results = envelope.results;
        if results.iter().filter(|r| r.status == OhStatus::Ok).count() > 1 {
            return Err(Error::provider(
                "oneharness",
                "multiple successful results cannot be consumed as a single verdict",
            ));
        }
        let settled = results
            .iter()
            .rposition(|r| r.status == OhStatus::Ok)
            .or_else(|| results.len().checked_sub(1))
            .ok_or_else(|| Error::provider("oneharness", "oneharness returned no results"))?;
        let result = results.remove(settled);
        if !output.status.success()
            && !(args.schema.is_some() && result.schema_valid == Some(false))
        {
            return Err(oh_failure(
                format!("oneharness:{}", args.harness),
                format!(
                    "oneharness exited with {}; {}",
                    output.status,
                    result.error.as_deref().unwrap_or(&result.stderr)
                ),
                result.failure_kind,
                result.status,
            ));
        }

        if result.status != OhStatus::Ok {
            let detail = result
                .error
                .filter(|e| !e.is_empty())
                .or_else(|| Some(result.stderr.clone()).filter(|s| !s.is_empty()))
                .unwrap_or_else(|| format!("status `{}`", result.status));
            let context = format!("oneharness:{}", args.harness);
            let message = format!("harness run failed: {detail}");
            return Err(oh_failure(
                context,
                message,
                result.failure_kind,
                result.status,
            ));
        }

        // Prefer oneharness's extracted `text`; fall back to raw stdout when a
        // harness's output shape defeats extraction (oneharness's documented
        // contract — see OhResult::stdout). Only a run that produced *neither* is
        // a real error.
        let text = select_reply_text(result.text, &result.stdout)
            .or_else(|| args.schema.map(|_| String::new()))
            .ok_or_else(|| {
                Error::provider(
                    format!("oneharness:{}", args.harness),
                    "harness produced neither extractable text nor stdout",
                )
            })?;
        let mock_calls = mock_files.as_ref().map(MockFiles::records).transpose()?;
        Ok(RunOutcome {
            structured: result.structured,
            schema_valid: result.schema_valid,
            text,
            session_id: result.session_id,
            usage: result.usage,
            events: tool_activity(result.events),
            skills_invoked: result.skills_invoked,
            mock_calls,
            history_file,
            sealed,
        })
    }

    /// Like [`OneharnessProvider::run`], but drives `oneharness run --stream`,
    /// forwarding each normalized tool event to `on_event` the instant it is
    /// observed. When `on_event` returns [`ControlFlow::Break`], the oneharness
    /// child is killed — closing its stream tears the harness down, so a bad turn
    /// is cut off instead of paid for in full — and the partial outcome (the
    /// events seen so far) is returned.
    fn run_streaming(
        &self,
        args: &RunArgs<'_>,
        on_event: &mut dyn FnMut(&ToolEvent) -> ControlFlow<()>,
    ) -> Result<RunOutcome> {
        let timeout = self.timeout_secs.to_string();
        let mut cmd = Command::new(&self.bin);
        // `--stream --format json` emits NDJSON: one `{"type":"event",…}` line
        // per tool event as observed, then a terminal
        // `{"type":"result","report":{…}}`. The format is explicit because
        // oneharness is making readable text the default `--stream` format, and
        // this parser only speaks the JSON protocol. `--stream` implies
        // `--events`; no `--compact` (the stream is line-oriented) and no
        // `--mode` (oneharness's default applies — see `run`).
        cmd.args([
            "run",
            "--harness",
            args.harness,
            "--stream",
            "--format",
            "json",
            "--events",
            "--timeout",
            &timeout,
            "--prompt-file",
            "-",
        ]);
        if !args.model.is_empty() {
            cmd.args(["--model", args.model]);
        }
        if let Some(system) = args.system {
            cmd.args(["--system", system]);
        }
        if let Some(cwd) = args.cwd {
            cmd.args(["--cwd", cwd]);
        }
        if let Some(resume) = args.resume {
            cmd.args(["--resume", resume]);
        }
        push_history_args(&mut cmd, args.history.as_ref());
        let mock_files = args.mocks.map(MockFiles::prepare).transpose()?;
        if let Some(files) = &mock_files {
            if let Some(rules) = &files.rules {
                cmd.arg("--mock-rules");
                cmd.arg(rules);
            }
            cmd.arg("--spy-file");
            cmd.arg(&files.spy);
        }
        let pointer = self.pointer_file(&mut cmd);

        let mut child = cmd
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| {
                Error::provider(
                    "oneharness",
                    format!(
                        "could not run `{}`: {e}. Is oneharness installed and on PATH?",
                        self.bin
                    ),
                )
            })?;

        // Write the prompt and close stdin so oneharness starts, then read its
        // NDJSON incrementally — events arrive live and we never deadlock on a
        // full stdout pipe.
        {
            let mut stdin = child
                .stdin
                .take()
                .ok_or_else(|| Error::provider("oneharness", "could not open oneharness stdin"))?;
            stdin.write_all(args.prompt.as_bytes()).map_err(|e| {
                Error::provider("oneharness", format!("could not write prompt: {e}"))
            })?;
        }

        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| Error::provider("oneharness", "could not open oneharness stdout"))?;
        let reader = BufReader::new(stdout);

        let mut events: Vec<ToolEvent> = Vec::new();
        let mut result_env: Option<serde_json::Result<OhEnvelope>> = None;
        let mut aborted = false;

        for line in reader.lines() {
            let line = line.map_err(|e| {
                Error::provider("oneharness", format!("could not read stream: {e}"))
            })?;
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            // Tolerate non-JSON log lines interleaved on the stream.
            let Ok(value) = serde_json::from_str::<serde_json::Value>(trimmed) else {
                continue;
            };
            match value.get("type").and_then(serde_json::Value::as_str) {
                Some("event") => {
                    let event = serde_json::from_value::<OhEvent>(value["event"].clone())
                        .ok()
                        .and_then(OhEvent::into_tool_event);
                    if let Some(event) = event {
                        let flow = on_event(&event);
                        events.push(event);
                        if flow.is_break() {
                            aborted = true;
                            let _ = child.kill();
                            break;
                        }
                    }
                }
                Some("result") => {
                    result_env = Some(serde_json::from_value::<OhEnvelope>(
                        value["report"].clone(),
                    ));
                }
                _ => {}
            }
        }

        let output = child.wait_with_output().map_err(|e| {
            Error::provider("oneharness", format!("oneharness did not complete: {e}"))
        })?;

        if aborted {
            // Torn down on purpose; return the partial turn (events seen so
            // far). The spy log may be torn mid-line by the kill, and an
            // aborted run is never scored, so no records are reported.
            return Ok(RunOutcome {
                structured: None,
                schema_valid: None,
                text: String::new(),
                session_id: None,
                usage: None,
                events,
                skills_invoked: None,
                mock_calls: None,
                // An aborted run is never scored or reviewed.
                history_file: None,
                sealed: None,
            });
        }

        let envelope = result_env
            .ok_or_else(|| {
                Error::provider(
                    "oneharness",
                    format!(
                        "oneharness stream produced no result; stderr: {}",
                        String::from_utf8_lossy(&output.stderr).trim()
                    ),
                )
            })?
            .map_err(|e| {
                Error::provider(
                    "oneharness",
                    format!(
                        "could not parse oneharness output: {e}; stderr: {}",
                        String::from_utf8_lossy(&output.stderr).trim()
                    ),
                )
            })?;
        let (envelope, sealed) = self.unseal(envelope, pointer.as_ref(), args)?;
        // `history_file` is on the run report, not per result — capture it
        // before consuming `results`.
        let history_file = envelope.history_file;
        let result = envelope
            .results
            .into_iter()
            .next()
            .ok_or_else(|| Error::provider("oneharness", "oneharness returned no results"))?;
        if result.status != OhStatus::Ok {
            let detail = result
                .error
                .filter(|e| !e.is_empty())
                .or_else(|| Some(result.stderr.clone()).filter(|s| !s.is_empty()))
                .unwrap_or_else(|| format!("status `{}`", result.status));
            let context = format!("oneharness:{}", args.harness);
            let message = format!("harness run failed: {detail}");
            return Err(oh_failure(
                context,
                message,
                result.failure_kind,
                result.status,
            ));
        }
        let text = select_reply_text(result.text, &result.stdout).ok_or_else(|| {
            Error::provider(
                format!("oneharness:{}", args.harness),
                "harness produced neither extractable text nor stdout",
            )
        })?;
        // Prefer the events we streamed; fall back to the result's events only if
        // the stream carried none. A sealed stream carried each event's
        // classification only, so the sealed record's own events stand.
        let events = if events.is_empty() || sealed.is_some() {
            tool_activity(result.events)
        } else {
            events
        };
        let mock_calls = mock_files.as_ref().map(MockFiles::records).transpose()?;
        Ok(RunOutcome {
            structured: result.structured,
            schema_valid: result.schema_valid,
            text,
            session_id: result.session_id,
            usage: result.usage,
            events,
            skills_invoked: result.skills_invoked,
            mock_calls,
            history_file,
            sealed,
        })
    }
}

impl Provider for OneharnessProvider {
    fn respond(
        &self,
        platform: &str,
        model: &str,
        skill: &SkillRef<'_>,
        messages: &[Message],
        session: Option<&str>,
    ) -> Result<AssistantTurn> {
        self.respond_with_mocks(platform, model, skill, messages, session, None)
    }

    fn respond_with_mocks(
        &self,
        platform: &str,
        model: &str,
        skill: &SkillRef<'_>,
        messages: &[Message],
        session: Option<&str>,
        mocks: Option<&MockPlan<'_>>,
    ) -> Result<AssistantTurn> {
        // If we have a real session to continue on a supporting harness, only
        // send the last user message — the harness still has its prior state.
        // Otherwise inline the whole transcript so harnesses without resume
        // still see the conversation.
        let prompt = if session.is_some() {
            latest_user_message(messages).unwrap_or_default()
        } else {
            render_transcript_for_respond(messages)
        };
        let history_name = self.history_name(platform, model, messages);
        let outcome = self.run(&RunArgs {
            schema: None,
            role: None,
            evaluator: None,
            harness: platform,
            model,
            prompt: &prompt,
            system: skill.instructions(),
            cwd: skill.workspace(),
            resume: session,
            mocks,
            history: history_name.as_deref().map(|name| HistoryArgs {
                dir: &self.history_dir,
                name,
            }),
        })?;
        let history_command = self.history_command(history_name.as_deref(), &outcome);
        Ok(AssistantTurn {
            message: outcome.text.trim().to_string(),
            done: false,
            usage: outcome.usage,
            session_id: outcome.session_id,
            events: outcome.events,
            mock_calls: outcome.mock_calls,
            skills_invoked: outcome.skills_invoked,
            history_command,
        })
    }

    fn respond_streaming(
        &self,
        platform: &str,
        model: &str,
        skill: &SkillRef<'_>,
        messages: &[Message],
        session: Option<&str>,
        on_event: &mut dyn FnMut(&ToolEvent) -> ControlFlow<()>,
    ) -> Result<AssistantTurn> {
        self.respond_streaming_with_mocks(platform, model, skill, messages, session, None, on_event)
    }

    // One over clippy's arg limit; the signature is respond_streaming's plus
    // the mock plan, and a params struct would obscure the trait symmetry.
    #[allow(clippy::too_many_arguments)]
    fn respond_streaming_with_mocks(
        &self,
        platform: &str,
        model: &str,
        skill: &SkillRef<'_>,
        messages: &[Message],
        session: Option<&str>,
        mocks: Option<&MockPlan<'_>>,
        on_event: &mut dyn FnMut(&ToolEvent) -> ControlFlow<()>,
    ) -> Result<AssistantTurn> {
        let prompt = if session.is_some() {
            latest_user_message(messages).unwrap_or_default()
        } else {
            render_transcript_for_respond(messages)
        };
        let history_name = self.history_name(platform, model, messages);
        let outcome = self.run_streaming(
            &RunArgs {
                schema: None,
                role: None,
                evaluator: None,
                harness: platform,
                model,
                prompt: &prompt,
                system: skill.instructions(),
                cwd: skill.workspace(),
                resume: session,
                mocks,
                history: history_name.as_deref().map(|name| HistoryArgs {
                    dir: &self.history_dir,
                    name,
                }),
            },
            on_event,
        )?;
        let history_command = self.history_command(history_name.as_deref(), &outcome);
        Ok(AssistantTurn {
            message: outcome.text.trim().to_string(),
            done: false,
            usage: outcome.usage,
            session_id: outcome.session_id,
            events: outcome.events,
            mock_calls: outcome.mock_calls,
            skills_invoked: outcome.skills_invoked,
            history_command,
        })
    }

    fn simulate_user(&self, model: &str, persona: &str, messages: &[Message]) -> Result<UserTurn> {
        let prompt = build_user_prompt(persona, messages);
        let mut args = RunArgs::plain(&self.judge_harness, model, &prompt);
        args.role = self.user_role.as_ref();
        args.evaluator = Some(&self.evaluator_overrides.simulated_user);
        let outcome = self.run(&args)?;
        Ok(UserTurn {
            message: outcome.text.trim().to_string(),
            stop: false,
            usage: outcome.usage,
        })
    }

    fn judge(
        &self,
        model: &str,
        query: &JudgeQuery<'_>,
        messages: &[Message],
    ) -> Result<JudgeVerdict> {
        let prompt = build_judge_prompt(query, messages);
        let schema = SchemaFile::prepare(query.kind)?;
        let mut args = RunArgs::plain(&self.judge_harness, model, &prompt);
        args.schema = Some(&schema.path);
        args.role = self.judge_role.as_ref();
        args.evaluator = Some(&self.evaluator_overrides.judge);
        let outcome = self.run(&args)?;
        let mut verdict = outcome
            .structured
            .as_ref()
            .filter(|_| outcome.schema_valid == Some(true))
            .and_then(|value| verdict_from_value(query.kind, value).ok())
            .map(Ok)
            .unwrap_or_else(|| parse_verdict(query.kind, &outcome.text))?;
        verdict.usage = outcome.usage;
        Ok(verdict)
    }

    fn supports_resume(&self, platform: &str) -> bool {
        supports_resume(platform)
    }
}

/// The harnesses oneharness's registry marks `supports_resume = true` — the
/// whole v0.37 matrix. Mirrored rather than probed so a run costs no extra
/// subprocess; `supports_resume_matches_the_real_registry` (the hermetic
/// oneharness suite) fails the moment the two disagree.
///
/// `true` is safe where a harness reports no session id headlessly (goose,
/// crush, copilot): `--resume` is only passed once oneharness has echoed a
/// `session_id`, otherwise the transcript is inlined. An unknown id is `false`.
#[must_use]
// llmlint: ignore-block[contracts_have_one_source_or_a_drift_gate] oneharness's registry is the source; this mirror's drift gate is `supports_resume_matches_the_real_registry`, run by `just test-oneharness` in CI's e2e-claude workflow — kept out of `just check` because that gate deliberately does not require the oneharness binary.
// llmlint: ignore[invalid_states_unrepresentable] Harness ids are an open domain owned by oneharness and read from free-form `platforms:` YAML; an enum would reject a valid newer id instead of routing it conservatively.
pub fn supports_resume(harness: &str) -> bool {
    matches!(
        harness,
        "claude-code" | "codex" | "opencode" | "goose" | "qwen" | "crush" | "copilot" | "cursor"
    )
}
// llmlint: ignore-end[contracts_have_one_source_or_a_drift_gate]

/// The centralized directory oneharness run history is written to, shared across
/// every skilltest invocation so past runs accumulate in one reviewable place
/// (rather than scattering per project the way oneharness's own default would).
///
/// Resolution: `SKILLTEST_HISTORY_DIR` if set (the escape hatch tests use);
/// otherwise `<state dir>/skilltest/oneharness-history`, where the state dir is
/// `$XDG_STATE_HOME` or, failing that, `$HOME/.local/state` — the same
/// convention oneharness follows across the Linux/macOS matrix. A last-resort
/// fallback uses the temp dir so the path is always absolute.
#[must_use]
pub fn default_history_dir() -> PathBuf {
    resolve_history_dir(
        std::env::var_os("SKILLTEST_HISTORY_DIR"),
        std::env::var_os("XDG_STATE_HOME"),
        std::env::var_os("HOME"),
    )
}

/// The pure core of [`default_history_dir`], parameterized on the three env
/// values so it can be tested without mutating the process environment.
fn resolve_history_dir(
    override_dir: Option<std::ffi::OsString>,
    xdg_state: Option<std::ffi::OsString>,
    home: Option<std::ffi::OsString>,
) -> PathBuf {
    if let Some(dir) = override_dir.filter(|d| !d.is_empty()) {
        return PathBuf::from(dir);
    }
    let state = xdg_state
        .filter(|d| !d.is_empty())
        .map(PathBuf::from)
        .or_else(|| {
            home.filter(|h| !h.is_empty())
                .map(|home| PathBuf::from(home).join(".local").join("state"))
        })
        .unwrap_or_else(std::env::temp_dir);
    state.join("skilltest").join("oneharness-history")
}

/// Append the history-recording flags for a skill run, when set.
fn push_history_args(cmd: &mut Command, history: Option<&HistoryArgs<'_>>) {
    if let Some(h) = history {
        cmd.arg("--history");
        cmd.arg("--history-dir");
        cmd.arg(h.dir);
        cmd.arg("--history-name");
        cmd.arg(h.name);
    }
}

/// A stable, review-friendly `oneharness --history-name` for a skill run.
///
/// It combines the platform, model, and a slug + short hash of the case's
/// opening user prompt so that: distinct cases (different prompts) get distinct
/// sessions; every turn of one case reuses the same name (the opening prompt is
/// constant across a run's turns), so a resumed multi-turn run stays one
/// reviewable session; and re-running a case reuses the name, so `history show`
/// (newest match wins) lands on the latest run. The result is filesystem- and
/// shell-safe by construction (lowercase ascii, digits, and `-`).
fn history_session_name(platform: &str, model: &str, messages: &[Message]) -> String {
    let seed = messages
        .iter()
        .find(|m| m.role == Role::User)
        .map_or("", |m| m.content.as_str());
    let model = if model.is_empty() { "default" } else { model };
    format!(
        "skilltest-{}-{}-{}-{:08x}",
        slug(platform),
        slug(model),
        slug(seed),
        (fnv1a(seed.as_bytes()) & 0xFFFF_FFFF) as u32,
    )
}

/// The command that replays a recorded run: `<bin> history show <name>
/// --history-dir <dir>`. `bin` and `dir` are shell-quoted in case of spaces;
/// `name` is safe by construction (see [`history_session_name`]).
fn history_view_command(bin: &str, dir: &Path, name: &str) -> String {
    format!(
        "{} history show {name} --history-dir {}",
        shell_quote(bin),
        shell_quote(&dir.to_string_lossy()),
    )
}

/// Lowercase-ascii/digit/`-` slug of `s`, hyphen-collapsed and capped to 32
/// chars, for use as a history-name segment. Empty input yields `x` so a name
/// never has an empty segment.
fn slug(s: &str) -> String {
    let mut out = String::with_capacity(s.len().min(32));
    let mut dash = false;
    for c in s.chars() {
        if c.is_ascii_alphanumeric() {
            out.push(c.to_ascii_lowercase());
            dash = false;
        } else if !out.is_empty() && !dash {
            out.push('-');
            dash = true;
        }
        if out.len() >= 32 {
            break;
        }
    }
    out.truncate(32);
    let trimmed = out.trim_matches('-');
    if trimmed.is_empty() {
        "x".to_string()
    } else {
        trimmed.to_string()
    }
}

/// FNV-1a (64-bit). Deterministic and dependency-free — used only to give a
/// history name a short, collision-resistant suffix per opening prompt.
fn fnv1a(bytes: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for &b in bytes {
        hash ^= u64::from(b);
        hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
    }
    hash
}

/// POSIX single-quote a value for display in a runnable command. Leaves an
/// already-safe token (letters, digits, and a few path chars) unquoted for
/// readability.
fn shell_quote(s: &str) -> String {
    let safe = !s.is_empty()
        && s.chars().all(|c| {
            c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '/' | '.' | ':' | '@' | '+' | '=')
        });
    if safe {
        return s.to_string();
    }
    let mut out = String::with_capacity(s.len() + 2);
    out.push('\'');
    for c in s.chars() {
        if c == '\'' {
            out.push_str("'\\''");
        } else {
            out.push(c);
        }
    }
    out.push('\'');
    out
}

/// A judge-only [`Provider`] that scores evals and plays the simulated user with
/// a *direct* model API call (Anthropic or OpenAI), rather than running them
/// through a harness.
///
/// Why this exists: routing the judge through a full agentic harness pays an
/// agent-loop cold start on every short verdict. A direct API call is one HTTP
/// round trip — faster and cheaper on API-key auth — and still reuses the exact
/// same judge/user prompts and tolerant verdict parsing as
/// [`OneharnessProvider`], so the two are directly comparable.
///
/// It does not run skills: `respond` returns an error. Compose it with a
/// skill-running provider via [`SplitProvider`] so the harness under test still
/// drives `respond`, while the judge runs on the API.
///
/// The request is sent with `curl` (Rust has no official vendor SDK). The API
/// key is read from an env var and passed through a private (`0600`) `curl`
/// config file, so it never appears in `argv` / `ps`.
pub struct ApiJudgeProvider {
    vendor: ApiVendor,
    api_key_env: String,
    endpoint: String,
    timeout_secs: u64,
    curl_bin: String,
    strict_json: bool,
}

/// How many times a transient API failure (rate limit / overload) is retried
/// before giving up, with exponential backoff between attempts.
const MAX_RETRIES: u32 = 2;

/// One model reply plus the usage the API reported for it.
#[derive(Debug)]
struct ChatOutcome {
    text: String,
    usage: Option<Usage>,
}

/// A minimal system prompt; the full judge / user-simulation instructions live
/// in the shared prompt builders, so this stays identical across vendors.
const JUDGE_SYSTEM: &str =
    "Follow the user's instructions exactly and respond with only what they ask for.";

impl ApiJudgeProvider {
    /// Build a provider from its configuration, resolving per-vendor defaults
    /// for the API-key env var and endpoint.
    #[must_use]
    pub fn new(config: &ApiJudgeConfig) -> Self {
        let api_key_env = config
            .api_key_env
            .clone()
            .unwrap_or_else(|| match config.vendor {
                ApiVendor::Anthropic => "ANTHROPIC_API_KEY".to_string(),
                ApiVendor::Openai => "OPENAI_API_KEY".to_string(),
            });
        let endpoint = config
            .base_url
            .clone()
            .unwrap_or_else(|| match config.vendor {
                ApiVendor::Anthropic => "https://api.anthropic.com/v1/messages".to_string(),
                ApiVendor::Openai => "https://api.openai.com/v1/chat/completions".to_string(),
            });
        Self {
            vendor: config.vendor,
            api_key_env,
            endpoint,
            timeout_secs: config.timeout_secs,
            curl_bin: config.curl_bin.clone(),
            strict_json: config.strict_json,
        }
    }

    /// One chat round trip: build the vendor request, POST it, parse the reply.
    /// `schema`, when set, constrains the reply to that JSON schema via the
    /// vendor's structured-outputs feature. Transient failures (rate limit /
    /// overload) are retried with exponential backoff.
    fn chat(
        &self,
        model: &str,
        system: &str,
        user: &str,
        schema: Option<serde_json::Value>,
    ) -> Result<ChatOutcome> {
        let key = std::env::var(&self.api_key_env).map_err(|_| {
            Error::provider_classified(
                "api-judge",
                format!("API key env var `{}` is not set", self.api_key_env),
                ProviderErrorKind::Auth,
            )
        })?;
        let body = build_chat_body(self.vendor, model, system, user, schema);
        let payload = serde_json::to_vec(&body)
            .map_err(|e| Error::provider("api-judge", format!("could not encode request: {e}")))?;

        let mut attempt = 0;
        loop {
            let result = self
                .run_curl(&key, &payload)
                .and_then(|raw| parse_chat_response(self.vendor, &raw));
            match result {
                Ok(outcome) => return Ok(outcome),
                Err(err) if attempt < MAX_RETRIES && is_retryable(&err) => {
                    attempt += 1;
                    std::thread::sleep(std::time::Duration::from_millis(500 * (1 << attempt)));
                }
                Err(err) => return Err(err),
            }
        }
    }

    /// Per-vendor request headers.
    fn headers(&self, key: &str) -> Vec<(String, String)> {
        match self.vendor {
            ApiVendor::Anthropic => vec![
                ("x-api-key".to_string(), key.to_string()),
                ("anthropic-version".to_string(), "2023-06-01".to_string()),
                ("content-type".to_string(), "application/json".to_string()),
            ],
            ApiVendor::Openai => vec![
                ("authorization".to_string(), format!("Bearer {key}")),
                ("content-type".to_string(), "application/json".to_string()),
            ],
        }
    }

    /// POST `body` via `curl`, with the URL + headers (including the API key) in
    /// a private config file so the key stays out of `argv`. Returns stdout.
    fn run_curl(&self, key: &str, body: &[u8]) -> Result<String> {
        let path = std::env::temp_dir().join(format!(
            "skilltest-judge-{}-{}.cfg",
            std::process::id(),
            curl_config_nonce()
        ));
        write_curl_config(&path, &self.endpoint, &self.headers(key), self.timeout_secs)?;
        let outcome = self.exec_curl(&path, body);
        // The key-bearing config is needed only for this one invocation.
        let _ = std::fs::remove_file(&path);
        outcome
    }

    fn exec_curl(&self, config_path: &std::path::Path, body: &[u8]) -> Result<String> {
        let mut child = Command::new(&self.curl_bin)
            .arg("--config")
            .arg(config_path)
            .arg("--data-binary")
            .arg("@-")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| {
                Error::provider(
                    "api-judge",
                    format!(
                        "could not run `{}`: {e}. Is curl installed and on PATH?",
                        self.curl_bin
                    ),
                )
            })?;

        child
            .stdin
            .as_mut()
            .ok_or_else(|| Error::provider("api-judge", "could not open curl stdin"))?
            .write_all(body)
            .map_err(|e| Error::provider("api-judge", format!("could not write request: {e}")))?;

        let output = child
            .wait_with_output()
            .map_err(|e| Error::provider("api-judge", format!("curl did not complete: {e}")))?;

        if !output.status.success() {
            let stderr = String::from_utf8_lossy(&output.stderr);
            let message = format!("curl failed ({}): {}", output.status, stderr.trim());
            // curl exit 28 is "operation timed out" (`--max-time` elapsed) — the
            // one curl status skilltest can classify structurally.
            return Err(match output.status.code() {
                Some(28) => {
                    Error::provider_classified("api-judge", message, ProviderErrorKind::Timeout)
                }
                _ => Error::provider("api-judge", message),
            });
        }
        Ok(String::from_utf8_lossy(&output.stdout).into_owned())
    }
}

impl Provider for ApiJudgeProvider {
    fn respond(
        &self,
        _platform: &str,
        _model: &str,
        _skill: &SkillRef<'_>,
        _messages: &[Message],
        _session: Option<&str>,
    ) -> Result<AssistantTurn> {
        Err(Error::provider(
            "api-judge",
            "the API judge does not run skills; use it as the judge in a SplitProvider",
        ))
    }

    fn simulate_user(&self, model: &str, persona: &str, messages: &[Message]) -> Result<UserTurn> {
        let prompt = build_user_prompt(persona, messages);
        // Free-form text reply — never schema-constrained.
        let outcome = self.chat(model, JUDGE_SYSTEM, &prompt, None)?;
        Ok(UserTurn {
            message: outcome.text.trim().to_string(),
            stop: false,
            usage: outcome.usage,
        })
    }

    fn judge(
        &self,
        model: &str,
        query: &JudgeQuery<'_>,
        messages: &[Message],
    ) -> Result<JudgeVerdict> {
        let prompt = build_judge_prompt(query, messages);
        // Constrain the verdict to the `{value, reason}` schema when strict JSON
        // is on, so the reply is guaranteed parseable rather than scraped.
        let schema = self.strict_json.then(|| verdict_schema(query.kind));
        let outcome = self.chat(model, JUDGE_SYSTEM, &prompt, schema)?;
        let mut verdict = parse_verdict(query.kind, &outcome.text)?;
        verdict.usage = outcome.usage;
        Ok(verdict)
    }
}

/// A [`Provider`] that runs skills with one provider and judges with another:
/// `respond` (and `supports_resume`) go to the skill-running provider; `judge`
/// and `simulate_user` go to the judge. This keeps harness fidelity for the
/// thing under test while letting the judge run on a fast, cheap, deterministic
/// backend (typically [`ApiJudgeProvider`]).
pub struct SplitProvider {
    responder: Box<dyn Provider>,
    judge: ApiJudgeProvider,
}

impl SplitProvider {
    /// Compose a skill-running `responder` with an API `judge`.
    #[must_use]
    pub fn new(responder: Box<dyn Provider>, judge: ApiJudgeProvider) -> Self {
        Self { responder, judge }
    }
}

impl Provider for SplitProvider {
    fn respond(
        &self,
        platform: &str,
        model: &str,
        skill: &SkillRef<'_>,
        messages: &[Message],
        session: Option<&str>,
    ) -> Result<AssistantTurn> {
        self.responder
            .respond(platform, model, skill, messages, session)
    }

    fn respond_with_mocks(
        &self,
        platform: &str,
        model: &str,
        skill: &SkillRef<'_>,
        messages: &[Message],
        session: Option<&str>,
        mocks: Option<&MockPlan<'_>>,
    ) -> Result<AssistantTurn> {
        self.responder
            .respond_with_mocks(platform, model, skill, messages, session, mocks)
    }

    // One over clippy's arg limit; the signature is respond_streaming's plus
    // the mock plan, and a params struct would obscure the trait symmetry.
    #[allow(clippy::too_many_arguments)]
    fn respond_streaming_with_mocks(
        &self,
        platform: &str,
        model: &str,
        skill: &SkillRef<'_>,
        messages: &[Message],
        session: Option<&str>,
        mocks: Option<&MockPlan<'_>>,
        on_event: &mut dyn FnMut(&ToolEvent) -> ControlFlow<()>,
    ) -> Result<AssistantTurn> {
        self.responder.respond_streaming_with_mocks(
            platform, model, skill, messages, session, mocks, on_event,
        )
    }

    fn simulate_user(&self, model: &str, persona: &str, messages: &[Message]) -> Result<UserTurn> {
        self.judge.simulate_user(model, persona, messages)
    }

    fn judge(
        &self,
        model: &str,
        query: &JudgeQuery<'_>,
        messages: &[Message],
    ) -> Result<JudgeVerdict> {
        self.judge.judge(model, query, messages)
    }

    fn supports_resume(&self, platform: &str) -> bool {
        self.responder.supports_resume(platform)
    }
}

/// A process-local monotonic counter, combined with the pid to make a unique
/// temp-file name for each concurrent `curl` config.
fn curl_config_nonce() -> u64 {
    use std::sync::atomic::{AtomicU64, Ordering};
    static COUNTER: AtomicU64 = AtomicU64::new(0);
    COUNTER.fetch_add(1, Ordering::Relaxed)
}

/// Escape a value for a double-quoted `curl` config entry.
fn curl_escape(value: &str) -> String {
    value.replace('\\', "\\\\").replace('"', "\\\"")
}

/// Write a `curl` config file (`0600` on Unix) carrying the URL, headers, and
/// timeout. The request body is streamed separately on stdin (`--data-binary
/// @-`), so it never needs escaping into this file.
fn write_curl_config(
    path: &std::path::Path,
    url: &str,
    headers: &[(String, String)],
    timeout_secs: u64,
) -> Result<()> {
    let mut config = String::new();
    config.push_str(&format!("url = \"{}\"\n", curl_escape(url)));
    config.push_str("request = \"POST\"\n");
    for (name, value) in headers {
        config.push_str(&format!("header = \"{}: {}\"\n", name, curl_escape(value)));
    }
    config.push_str(&format!("max-time = {timeout_secs}\n"));
    config.push_str("silent\nshow-error\n");

    let mut options = std::fs::OpenOptions::new();
    options.write(true).create(true).truncate(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt as _;
        options.mode(0o600);
    }
    let mut file = options
        .open(path)
        .map_err(|e| Error::provider("api-judge", format!("could not write curl config: {e}")))?;
    file.write_all(config.as_bytes())
        .map_err(|e| Error::provider("api-judge", format!("could not write curl config: {e}")))?;
    Ok(())
}

/// The JSON schema a judge verdict must match: `{value, reason}` with `value`
/// typed by the eval kind. Numeric bounds are intentionally omitted — vendor
/// structured outputs don't enforce `minimum`/`maximum`, and the runner already
/// range-checks the parsed value.
fn verdict_schema(kind: JudgeKind) -> serde_json::Value {
    let value_type = match kind {
        JudgeKind::Boolean => "boolean",
        JudgeKind::Numeric => "number",
    };
    serde_json::json!({
        "type": "object",
        "properties": {
            "value": { "type": value_type },
            "reason": { "type": "string" },
        },
        "required": ["value", "reason"],
        "additionalProperties": false,
    })
}

/// Build the JSON request body for one chat completion. Outgoing data, so it is
/// constructed directly; responses are parsed into typed models below. When
/// `schema` is set, the vendor's structured-outputs field is added so the reply
/// is guaranteed to match it.
fn build_chat_body(
    vendor: ApiVendor,
    model: &str,
    system: &str,
    user: &str,
    schema: Option<serde_json::Value>,
) -> serde_json::Value {
    match vendor {
        ApiVendor::Anthropic => {
            let mut body = serde_json::json!({
                "model": model,
                "max_tokens": 1024,
                "system": system,
                "messages": [{ "role": "user", "content": user }],
            });
            if let Some(schema) = schema {
                body["output_config"] =
                    serde_json::json!({ "format": { "type": "json_schema", "schema": schema } });
            }
            body
        }
        ApiVendor::Openai => {
            let mut body = serde_json::json!({
                "model": model,
                "max_tokens": 1024,
                "messages": [
                    { "role": "system", "content": system },
                    { "role": "user", "content": user },
                ],
            });
            if let Some(schema) = schema {
                body["response_format"] = serde_json::json!({
                    "type": "json_schema",
                    "json_schema": { "name": "verdict", "strict": true, "schema": schema },
                });
            }
            body
        }
    }
}

/// True iff the error is a transient API condition worth retrying.
fn is_retryable(err: &Error) -> bool {
    matches!(
        err,
        Error::Provider {
            kind: Some(ProviderErrorKind::RateLimit | ProviderErrorKind::Overloaded),
            ..
        }
    )
}

// Typed views of the vendor responses (trust-boundary input — always parsed,
// never string-matched).

#[derive(Deserialize)]
struct ApiErrorBody {
    /// The vendor's error `type`, classified as it is read; `None` when the
    /// vendor named no class skilltest maps to a category.
    #[serde(rename = "type", default, deserialize_with = "api_error_kind")]
    kind: Option<ProviderErrorKind>,
    #[serde(default)]
    message: Option<String>,
}

fn api_error_kind<'de, D: serde::Deserializer<'de>>(
    de: D,
) -> std::result::Result<Option<ProviderErrorKind>, D::Error> {
    Ok(classify_api_error(
        Option::<String>::deserialize(de)?.as_deref(),
    ))
}

// llmlint: ignore-block[contracts_have_one_source_or_a_drift_gate] The vendor's Messages API has no Rust model to generate from, and this reads one tag and one field of it: a block type it does not name is read past rather than refused, so a new block type cannot break it. The real API holds the rest: live/judge-api (`just test-judge-api`, e2e-judge-api.yml) parses a real reply through this type.
/// One content block of an Anthropic reply. Only text carries the verdict;
/// every other block type (thinking, tool use, …) is read past.
#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum AnthropicBlock {
    Text {
        text: String,
    },
    #[serde(other)]
    Other,
}
// llmlint: ignore-end[contracts_have_one_source_or_a_drift_gate]

/// Why the vendor stopped generating: its own label, reported verbatim when a
/// reply carries no text and never branched on.
#[derive(Deserialize)]
#[serde(transparent)]
struct StopReason(String);

impl std::fmt::Debug for StopReason {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        std::fmt::Debug::fmt(&self.0, f)
    }
}

#[derive(Deserialize)]
struct AnthropicUsage {
    #[serde(default)]
    input_tokens: Option<u64>,
    #[serde(default)]
    output_tokens: Option<u64>,
}

#[derive(Deserialize)]
struct AnthropicResponse {
    #[serde(default)]
    content: Vec<AnthropicBlock>,
    #[serde(default)]
    usage: Option<AnthropicUsage>,
    #[serde(default)]
    stop_reason: Option<StopReason>,
    #[serde(default)]
    error: Option<ApiErrorBody>,
}

#[derive(Deserialize)]
struct OpenAiMessage {
    #[serde(default)]
    content: Option<String>,
}

#[derive(Deserialize)]
struct OpenAiChoice {
    #[serde(default)]
    message: Option<OpenAiMessage>,
}

#[derive(Deserialize)]
struct OpenAiUsage {
    #[serde(default)]
    prompt_tokens: Option<u64>,
    #[serde(default)]
    completion_tokens: Option<u64>,
}

#[derive(Deserialize)]
struct OpenAiResponse {
    #[serde(default)]
    choices: Vec<OpenAiChoice>,
    #[serde(default)]
    usage: Option<OpenAiUsage>,
    #[serde(default)]
    error: Option<ApiErrorBody>,
}

/// Map a vendor error `type` onto skilltest's classified provider-error kinds so
/// consumers get the same categories (and the CLI the same pointed hints) it
/// gives for harness failures.
fn classify_api_error(kind: Option<&str>) -> Option<ProviderErrorKind> {
    match kind? {
        "authentication_error" | "invalid_api_key" | "permission_error" => {
            Some(ProviderErrorKind::Auth)
        }
        "rate_limit_error" | "rate_limit_exceeded" => Some(ProviderErrorKind::RateLimit),
        "insufficient_quota" | "billing_error" => Some(ProviderErrorKind::Quota),
        "not_found_error" => Some(ProviderErrorKind::ModelNotFound),
        // Transient server-side conditions — surfaced as `overloaded` so the
        // runner retries them (see `is_retryable`).
        "overloaded_error" | "api_error" | "server_error" | "service_unavailable" => {
            Some(ProviderErrorKind::Overloaded)
        }
        _ => None,
    }
}

fn api_error(err: ApiErrorBody) -> Error {
    let message = err
        .message
        .unwrap_or_else(|| "API returned an error".to_string());
    match err.kind {
        Some(kind) => Error::provider_classified("api-judge", message, kind),
        None => Error::provider("api-judge", message),
    }
}

/// Take the first chars of `raw` for an error message, on a UTF-8 boundary.
fn truncate_for_error(raw: &str) -> String {
    raw.chars().take(500).collect()
}

/// Parse a vendor chat response into the reply text plus normalized usage.
fn parse_chat_response(vendor: ApiVendor, raw: &str) -> Result<ChatOutcome> {
    match vendor {
        ApiVendor::Anthropic => {
            let resp: AnthropicResponse = serde_json::from_str(raw.trim()).map_err(|e| {
                Error::provider(
                    "api-judge",
                    format!(
                        "could not parse API response: {e}; got: {}",
                        truncate_for_error(raw)
                    ),
                )
            })?;
            if let Some(err) = resp.error {
                return Err(api_error(err));
            }
            let text = resp
                .content
                .iter()
                .filter_map(|block| match block {
                    AnthropicBlock::Text { text } => Some(text.as_str()),
                    AnthropicBlock::Other => None,
                })
                .collect::<String>();
            if text.trim().is_empty() {
                return Err(Error::provider(
                    "api-judge",
                    format!(
                        "judge returned no text (stop_reason: {:?})",
                        resp.stop_reason
                    ),
                ));
            }
            let usage = resp.usage.map(|u| Usage {
                input_tokens: u.input_tokens,
                output_tokens: u.output_tokens,
                cost_usd: None,
            });
            Ok(ChatOutcome { text, usage })
        }
        ApiVendor::Openai => {
            let resp: OpenAiResponse = serde_json::from_str(raw.trim()).map_err(|e| {
                Error::provider(
                    "api-judge",
                    format!(
                        "could not parse API response: {e}; got: {}",
                        truncate_for_error(raw)
                    ),
                )
            })?;
            if let Some(err) = resp.error {
                return Err(api_error(err));
            }
            let text = resp
                .choices
                .into_iter()
                .next()
                .and_then(|c| c.message)
                .and_then(|m| m.content)
                .unwrap_or_default();
            if text.trim().is_empty() {
                return Err(Error::provider("api-judge", "judge returned no text"));
            }
            let usage = resp.usage.map(|u| Usage {
                input_tokens: u.prompt_tokens,
                output_tokens: u.completion_tokens,
                cost_usd: None,
            });
            Ok(ChatOutcome { text, usage })
        }
    }
}

/// Render the conversation as `Role: content` lines for inlining in a prompt.
/// Used by the simulated user and the no-resume fallback path of `respond`;
/// judges use [`render_judge_transcript`], which adds the recorded tool events.
fn render_transcript(messages: &[Message]) -> String {
    messages
        .iter()
        .map(|m| format!("{}: {}", role_label(m.role), m.content))
        .collect::<Vec<_>>()
        .join("\n")
}

fn role_label(role: Role) -> &'static str {
    match role {
        Role::User => "User",
        Role::Assistant => "Assistant",
        Role::System => "System",
    }
}

/// The most characters of one tool event's output a judge prompt carries; the
/// rest is cut and its length stated, so one huge result cannot crowd out the
/// rest of the transcript.
const JUDGE_EVENT_OUTPUT_LIMIT: usize = 8_192;

const UNAVAILABLE: &str = "(unavailable: not recorded)";

/// Render the conversation for a judge: the `Role: content` lines of
/// [`render_transcript`], with each turn's recorded tool events, in turn order,
/// ahead of that turn's reply text. Judges need this to check criteria about
/// what the skill did or what a tool returned against the recording rather
/// than against the assistant's own account of it.
fn render_judge_transcript(messages: &[Message]) -> String {
    let mut out = Vec::new();
    for m in messages {
        if !m.events.is_empty() {
            out.push(format!(
                "[{} tool activity: {} recorded event(s), in order, as the harness \
                 recorded them]",
                role_label(m.role),
                m.events.len()
            ));
            for (i, event) in m.events.iter().enumerate() {
                out.push(render_judge_event(i + 1, event));
            }
            out.push("[end of tool activity]".to_string());
        }
        out.push(format!("{}: {}", role_label(m.role), m.content));
    }
    out.join("\n")
}

fn render_judge_event(position: usize, event: &ToolEvent) -> String {
    let name = event.name.as_deref().unwrap_or(UNAVAILABLE);
    let input = event
        .input
        .as_ref()
        .map_or_else(|| UNAVAILABLE.to_string(), serde_json::Value::to_string);
    let output = event
        .output
        .as_deref()
        .map_or_else(|| UNAVAILABLE.to_string(), bounded_event_output);
    format!(
        "--- tool event {position} ---\nkind: {kind}\nname: {name}\ninput: {input}\noutput: {output}",
        kind = event.kind,
    )
}

fn bounded_event_output(output: &str) -> String {
    let total = output.chars().count();
    if total <= JUDGE_EVENT_OUTPUT_LIMIT {
        return output.to_string();
    }
    let kept: String = output.chars().take(JUDGE_EVENT_OUTPUT_LIMIT).collect();
    format!(
        "{kept}\n[output truncated: {omitted} of {total} characters omitted]",
        omitted = total - JUDGE_EVENT_OUTPUT_LIMIT,
    )
}

/// The prompt for `respond` when we cannot resume a harness session: inline the
/// whole conversation so the stateless harness call sees it. The skill is
/// passed separately as `--system`, so it does *not* appear here.
fn render_transcript_for_respond(messages: &[Message]) -> String {
    format!(
        "Conversation so far (most recent last):\n{}\n\n\
         Write only the assistant's next reply, following your system \
         instructions. Output the reply text and nothing else.",
        render_transcript(messages),
    )
}

/// The most recent user message in the transcript — used as the next-turn
/// prompt when resuming a real harness session.
fn latest_user_message(messages: &[Message]) -> Option<String> {
    messages
        .iter()
        .rev()
        .find(|m| m.role == Role::User)
        .map(|m| m.content.clone())
}

fn build_user_prompt(persona: &str, messages: &[Message]) -> String {
    format!(
        "You are role-playing the USER in a conversation with an AI assistant. \
         Stay in character:\n\n{persona}\n\n\
         Conversation so far (most recent last):\n{transcript}\n\n\
         Write only the user's next message. Output the message text and nothing \
         else.",
        transcript = render_transcript(messages),
    )
}

fn build_judge_prompt(query: &JudgeQuery<'_>, messages: &[Message]) -> String {
    let transcript = render_judge_transcript(messages);
    match query.kind {
        JudgeKind::Boolean => format!(
            "You are a strict, careful evaluator of an AI assistant's behavior.\n\n\
             Criterion: {criterion}\n\n\
             Transcript:\n{transcript}\n\n\
             Decide whether the criterion is satisfied. Respond with ONLY a \
             single-line JSON object and nothing else:\n\
             {{\"value\": true or false, \"reason\": \"<one short sentence>\"}}",
            criterion = query.criterion,
        ),
        JudgeKind::Numeric => {
            let (min, max) = query.scale.unwrap_or((0.0, 10.0));
            format!(
                "You are a strict, careful evaluator of an AI assistant's behavior.\n\n\
                 Criterion: {criterion}\n\n\
                 Transcript:\n{transcript}\n\n\
                 Score how well the criterion is satisfied on a scale from {min} to \
                 {max} (inclusive). Respond with ONLY a single-line JSON object and \
                 nothing else:\n\
                 {{\"value\": <number between {min} and {max}>, \"reason\": \"<one short sentence>\"}}",
                criterion = query.criterion,
            )
        }
    }
}

/// Enumerate complete objects, accounting for quoted braces and escapes. Starting
/// at each opening brace also recovers a verdict after an unrelated malformed fragment.
fn json_objects(text: &str) -> impl Iterator<Item = &str> {
    let mut consumed = 0;
    text.match_indices('{').filter_map(move |(start, _)| {
        if start < consumed {
            return None;
        }
        let mut depth = 0;
        let mut quoted = false;
        let mut escaped = false;
        for (offset, ch) in text[start..].char_indices() {
            if quoted {
                if escaped {
                    escaped = false;
                } else if ch == '\\' {
                    escaped = true;
                } else if ch == '"' {
                    quoted = false;
                }
            } else {
                match ch {
                    '"' => quoted = true,
                    '{' => depth += 1,
                    '}' => {
                        depth -= 1;
                        if depth == 0 {
                            let object = &text[start..start + offset + 1];
                            if serde_json::from_str::<serde_json::Value>(object).is_ok() {
                                consumed = start + offset + 1;
                            }
                            return Some(object);
                        }
                    }
                    _ => {}
                }
            }
        }
        None
    })
}

#[cfg(test)]
fn extract_json_object(text: &str) -> Option<&str> {
    json_objects(text).next()
}

fn parse_verdict(kind: JudgeKind, text: &str) -> Result<JudgeVerdict> {
    let mut last = None;
    let mut problem = None;
    for object in json_objects(text) {
        if let Ok(value) = serde_json::from_str::<serde_json::Value>(object) {
            match verdict_from_value(kind, &value) {
                Ok(verdict) => last = Some(verdict),
                Err(error) => problem = Some(error),
            }
        }
    }
    last.ok_or_else(|| problem.unwrap_or_else(|| Error::provider(
        "oneharness:judge", format!("judge did not return a usable JSON verdict; got: {text}. Return an object with a correctly typed `value`."))))
}

fn verdict_from_value(kind: JudgeKind, value: &serde_json::Value) -> Result<JudgeVerdict> {
    let reason = value
        .get("reason")
        .and_then(serde_json::Value::as_str)
        .unwrap_or("")
        .to_string();
    let raw = value
        .get("value")
        .ok_or_else(|| Error::provider("oneharness:judge", "judge verdict has no `value` field"))?;

    let verdict_value = match kind {
        JudgeKind::Boolean => JudgeValue::Bool(raw.as_bool().ok_or_else(|| {
            Error::provider(
                "oneharness:judge",
                format!("boolean judge `value` was not a bool: {raw}"),
            )
        })?),
        JudgeKind::Numeric => JudgeValue::Number(raw.as_f64().ok_or_else(|| {
            Error::provider(
                "oneharness:judge",
                format!("numeric judge `value` was not a number: {raw}"),
            )
        })?),
    };

    Ok(JudgeVerdict {
        value: verdict_value,
        reason,
        usage: None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn empty_argv_is_rejected() {
        assert!(CommandProvider::new(vec![]).is_err());
    }

    #[test]
    fn request_serializes_with_op_tag() {
        let req = ProviderRequest::Judge {
            model: "m",
            kind: JudgeKind::Numeric,
            criterion: "polite",
            min: Some(0.0),
            max: Some(10.0),
            messages: &[],
        };
        let json = serde_json::to_string(&req).unwrap();
        assert!(json.contains("\"op\":\"judge\""));
        assert!(json.contains("\"kind\":\"numeric\""));
    }

    #[test]
    fn respond_no_session_inlines_transcript_but_not_skill() {
        // The skill is passed via --system now, so the prompt the harness sees
        // for respond carries only the transcript.
        let messages = [
            Message::user("Hi"),
            Message::assistant("Hello"),
            Message::user("Again?"),
        ];
        let prompt = render_transcript_for_respond(&messages);
        assert!(prompt.contains("User: Hi"));
        assert!(prompt.contains("Assistant: Hello"));
        assert!(prompt.contains("User: Again?"));
        // The skill body must not leak here — it belongs in --system.
        assert!(!prompt.contains("SKILL"));
    }

    #[test]
    fn respond_with_session_sends_only_latest_user_message() {
        let messages = [
            Message::user("Hi"),
            Message::assistant("Hello"),
            Message::user("Again?"),
        ];
        assert_eq!(latest_user_message(&messages).as_deref(), Some("Again?"));
    }

    #[test]
    fn extracts_json_from_fenced_or_prose_text() {
        assert_eq!(
            extract_json_object("```json\n{\"value\": true}\n```"),
            Some("{\"value\": true}")
        );
        assert_eq!(
            extract_json_object("Sure! {\"value\": 8, \"reason\": \"x\"} done"),
            Some("{\"value\": 8, \"reason\": \"x\"}")
        );
        assert_eq!(extract_json_object("no json here"), None);
    }

    #[test]
    fn parses_boolean_and_numeric_verdicts() {
        let b = parse_verdict(JudgeKind::Boolean, "{\"value\": true, \"reason\": \"ok\"}").unwrap();
        assert!(matches!(b.value, JudgeValue::Bool(true)));
        assert_eq!(b.reason, "ok");

        let n =
            parse_verdict(JudgeKind::Numeric, "{\"value\": 8.5, \"reason\": \"good\"}").unwrap();
        assert!(matches!(n.value, JudgeValue::Number(v) if (v - 8.5).abs() < f64::EPSILON));
    }

    #[test]
    fn verdict_with_wrong_value_type_errors() {
        assert!(parse_verdict(JudgeKind::Boolean, "{\"value\": 3}").is_err());
        assert!(parse_verdict(JudgeKind::Numeric, "{\"value\": true}").is_err());
        assert!(parse_verdict(JudgeKind::Boolean, "no json").is_err());
    }

    #[test]
    fn usage_accumulates_independently_per_field() {
        let mut total = Usage::default();
        total.add(&Usage {
            input_tokens: Some(10),
            output_tokens: None,
            cost_usd: Some(0.01),
        });
        total.add(&Usage {
            input_tokens: Some(5),
            output_tokens: Some(3),
            cost_usd: None,
        });
        assert_eq!(total.input_tokens, Some(15));
        assert_eq!(total.output_tokens, Some(3));
        assert!((total.cost_usd.unwrap() - 0.01).abs() < f64::EPSILON);
        assert!(!total.is_empty());
    }

    #[test]
    fn reply_text_prefers_extracted_then_falls_back_to_stdout() {
        // Extracted text wins when present.
        assert_eq!(
            select_reply_text(Some("clean reply".into()), "raw noise"),
            Some("clean reply".into())
        );
        // Null/blank extracted text falls back to raw stdout (the contract's
        // escape hatch when oneharness can't extract but the reply is in stdout).
        assert_eq!(
            select_reply_text(None, "{\"type\":\"text\",\"part\":{\"text\":\"pong\"}}"),
            Some("{\"type\":\"text\",\"part\":{\"text\":\"pong\"}}".into())
        );
        assert_eq!(
            select_reply_text(Some("   ".into()), "fallback"),
            Some("fallback".into())
        );
        // Neither present is the only real error.
        assert_eq!(select_reply_text(None, "   \n"), None);
        assert_eq!(select_reply_text(Some(String::new()), ""), None);
    }

    #[test]
    fn supports_resume_covers_known_harnesses() {
        // Every harness in the oneharness v0.37 registry (the drift alarm in
        // the skilltest-oneharness-e2e suite holds this to the real
        // `oneharness list`).
        for harness in [
            "claude-code",
            "codex",
            "opencode",
            "goose",
            "qwen",
            "crush",
            "copilot",
            "cursor",
        ] {
            assert!(supports_resume(harness), "{harness}");
        }
        // An id oneharness does not register is never assumed resumable.
        assert!(!supports_resume("not-a-harness"));
        assert!(!supports_resume(""));
    }

    #[test]
    fn slug_is_lowercase_hyphenated_and_bounded() {
        assert_eq!(slug("Greet Dr. Smith!"), "greet-dr-smith");
        assert_eq!(slug("  --weird__name-- "), "weird-name");
        // Empty / punctuation-only input never yields an empty segment.
        assert_eq!(slug(""), "x");
        assert_eq!(slug("!!!"), "x");
        // Capped at 32 chars, with no trailing hyphen.
        let long = slug(&"a b ".repeat(40));
        assert!(long.len() <= 32, "len {}", long.len());
        assert!(!long.ends_with('-'));
    }

    #[test]
    fn history_session_name_is_stable_and_case_distinguishing() {
        let a = [Message::user("Greet Dr. Smith")];
        let b = [Message::user("Book an appointment")];
        // Same inputs → same name (so re-runs and later turns reuse the session).
        assert_eq!(
            history_session_name("claude-code", "sonnet", &a),
            history_session_name("claude-code", "sonnet", &a),
        );
        // Different opening prompts → different names (each case is reviewable
        // on its own).
        assert_ne!(
            history_session_name("claude-code", "sonnet", &a),
            history_session_name("claude-code", "sonnet", &b),
        );
        let name = history_session_name("claude-code", "sonnet", &a);
        assert!(name.starts_with("skilltest-claude-code-sonnet-greet-dr-smith-"));
        // Shell/filesystem-safe by construction.
        assert!(name
            .chars()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-'));
        // An empty model becomes a concrete segment, never a blank.
        assert!(history_session_name("cursor", "", &a).contains("-default-"));
    }

    #[test]
    fn shell_quote_leaves_safe_tokens_and_wraps_the_rest() {
        assert_eq!(shell_quote("oneharness"), "oneharness");
        assert_eq!(shell_quote("/a/b-c.d"), "/a/b-c.d");
        assert_eq!(shell_quote("has space"), "'has space'");
        // Embedded single quotes are escaped with the POSIX '\'' idiom.
        assert_eq!(shell_quote("a'b"), "'a'\\''b'");
        assert_eq!(shell_quote(""), "''");
    }

    #[test]
    fn history_view_command_is_runnable() {
        let cmd = history_view_command(
            "oneharness",
            Path::new("/home/u/.local/state/skilltest/oneharness-history"),
            "skilltest-claude-code-sonnet-greet-1a2b3c4d",
        );
        assert_eq!(
            cmd,
            "oneharness history show skilltest-claude-code-sonnet-greet-1a2b3c4d \
             --history-dir /home/u/.local/state/skilltest/oneharness-history",
        );
        // A directory with spaces is quoted so the command stays runnable.
        let spaced = history_view_command("oneharness", Path::new("/tmp/my runs"), "n");
        assert!(spaced.contains("--history-dir '/tmp/my runs'"), "{spaced}");
    }

    #[test]
    fn new_resolves_default_history_dir_when_config_unset() {
        // A default config leaves `history_dir` unset, so the provider resolves
        // the centralized default (a non-empty path) with history on.
        let provider = OneharnessProvider::new(&OneharnessConfig::default());
        assert!(provider.history);
        assert!(!provider.history_dir.as_os_str().is_empty());

        // An explicit dir is used verbatim.
        let provider = OneharnessProvider::new(&OneharnessConfig {
            history_dir: Some("/shared/hist".to_string()),
            ..OneharnessConfig::default()
        });
        assert_eq!(provider.history_dir, PathBuf::from("/shared/hist"));
    }

    #[test]
    fn resolve_history_dir_prefers_override_then_xdg_then_home() {
        use std::ffi::OsString;
        let os = |s: &str| Some(OsString::from(s));

        // The explicit override wins over everything.
        assert_eq!(
            resolve_history_dir(os("/shared/history"), os("/xdg"), os("/home/u")),
            PathBuf::from("/shared/history"),
        );
        // Otherwise XDG_STATE_HOME, under a skilltest namespace.
        assert_eq!(
            resolve_history_dir(None, os("/xdg/state"), os("/home/u")),
            PathBuf::from("/xdg/state/skilltest/oneharness-history"),
        );
        // Otherwise ~/.local/state.
        assert_eq!(
            resolve_history_dir(None, None, os("/home/u")),
            PathBuf::from("/home/u/.local/state/skilltest/oneharness-history"),
        );
        // Empty values are ignored (treated as unset).
        assert_eq!(
            resolve_history_dir(os(""), Some(OsString::new()), os("/home/u")),
            PathBuf::from("/home/u/.local/state/skilltest/oneharness-history"),
        );
        // With nothing set it still yields an absolute path under the temp dir.
        assert!(resolve_history_dir(None, None, None).ends_with("skilltest/oneharness-history"));
    }

    fn api_config(vendor: ApiVendor) -> ApiJudgeConfig {
        ApiJudgeConfig {
            vendor,
            api_key_env: None,
            base_url: None,
            timeout_secs: 60,
            curl_bin: "curl".to_string(),
            strict_json: true,
        }
    }

    #[test]
    fn api_judge_resolves_vendor_defaults() {
        let anthropic = ApiJudgeProvider::new(&api_config(ApiVendor::Anthropic));
        assert_eq!(anthropic.api_key_env, "ANTHROPIC_API_KEY");
        assert_eq!(anthropic.endpoint, "https://api.anthropic.com/v1/messages");

        let openai = ApiJudgeProvider::new(&api_config(ApiVendor::Openai));
        assert_eq!(openai.api_key_env, "OPENAI_API_KEY");
        assert_eq!(
            openai.endpoint,
            "https://api.openai.com/v1/chat/completions"
        );
    }

    #[test]
    fn api_judge_honors_overrides() {
        let provider = ApiJudgeProvider::new(&ApiJudgeConfig {
            vendor: ApiVendor::Openai,
            api_key_env: Some("MY_KEY".to_string()),
            base_url: Some("https://proxy.example/v1/chat/completions".to_string()),
            timeout_secs: 5,
            curl_bin: "curl".to_string(),
            strict_json: true,
        });
        assert_eq!(provider.api_key_env, "MY_KEY");
        assert_eq!(
            provider.endpoint,
            "https://proxy.example/v1/chat/completions"
        );
    }

    #[test]
    fn build_chat_body_shapes_per_vendor() {
        let anthropic = build_chat_body(ApiVendor::Anthropic, "claude-x", "sys", "hi", None);
        assert_eq!(anthropic["model"], "claude-x");
        assert_eq!(anthropic["system"], "sys");
        assert_eq!(anthropic["messages"][0]["role"], "user");
        // Anthropic carries the system prompt in its own top-level field.
        assert_eq!(anthropic["messages"].as_array().unwrap().len(), 1);
        // No schema requested → no structured-outputs field.
        assert!(anthropic.get("output_config").is_none());

        let openai = build_chat_body(ApiVendor::Openai, "gpt-x", "sys", "hi", None);
        assert_eq!(openai["messages"][0]["role"], "system");
        assert_eq!(openai["messages"][1]["role"], "user");
        assert!(openai.get("system").is_none());
        assert!(openai.get("response_format").is_none());
    }

    #[test]
    fn build_chat_body_attaches_strict_schema_per_vendor() {
        let schema = verdict_schema(JudgeKind::Boolean);
        let anthropic = build_chat_body(
            ApiVendor::Anthropic,
            "claude-x",
            "sys",
            "hi",
            Some(schema.clone()),
        );
        // Anthropic uses output_config.format.
        assert_eq!(anthropic["output_config"]["format"]["type"], "json_schema");
        assert_eq!(
            anthropic["output_config"]["format"]["schema"]["properties"]["value"]["type"],
            "boolean"
        );

        let numeric = verdict_schema(JudgeKind::Numeric);
        let openai = build_chat_body(ApiVendor::Openai, "gpt-x", "sys", "hi", Some(numeric));
        // OpenAI uses response_format.json_schema with strict: true.
        assert_eq!(openai["response_format"]["type"], "json_schema");
        assert_eq!(openai["response_format"]["json_schema"]["strict"], true);
        assert_eq!(
            openai["response_format"]["json_schema"]["schema"]["properties"]["value"]["type"],
            "number"
        );
    }

    #[test]
    fn verdict_schema_requires_value_and_reason_with_no_extras() {
        let schema = verdict_schema(JudgeKind::Numeric);
        assert_eq!(schema["additionalProperties"], false);
        let required: Vec<&str> = schema["required"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_str().unwrap())
            .collect();
        assert_eq!(required, ["value", "reason"]);
    }

    #[test]
    fn parses_anthropic_success_with_usage() {
        let raw = r#"{"content":[{"type":"text","text":"{\"value\": true}"}],
            "stop_reason":"end_turn","usage":{"input_tokens":12,"output_tokens":3}}"#;
        let outcome = parse_chat_response(ApiVendor::Anthropic, raw).unwrap();
        assert_eq!(outcome.text, "{\"value\": true}");
        let usage = outcome.usage.unwrap();
        assert_eq!(usage.input_tokens, Some(12));
        assert_eq!(usage.output_tokens, Some(3));
        assert!(usage.cost_usd.is_none());
    }

    #[test]
    fn parses_openai_success_with_usage() {
        let raw = r#"{"choices":[{"message":{"content":"{\"value\": 8}"}}],
            "usage":{"prompt_tokens":20,"completion_tokens":4}}"#;
        let outcome = parse_chat_response(ApiVendor::Openai, raw).unwrap();
        assert_eq!(outcome.text, "{\"value\": 8}");
        let usage = outcome.usage.unwrap();
        assert_eq!(usage.input_tokens, Some(20));
        assert_eq!(usage.output_tokens, Some(4));
    }

    #[test]
    fn parses_and_classifies_api_errors() {
        let auth = r#"{"error":{"type":"authentication_error","message":"bad key"}}"#;
        let err = parse_chat_response(ApiVendor::Anthropic, auth).unwrap_err();
        assert!(matches!(
            err,
            Error::Provider {
                kind: Some(ProviderErrorKind::Auth),
                ..
            }
        ));

        let rate = r#"{"error":{"type":"rate_limit_exceeded","message":"slow down"}}"#;
        let err = parse_chat_response(ApiVendor::Openai, rate).unwrap_err();
        assert!(matches!(
            err,
            Error::Provider {
                kind: Some(ProviderErrorKind::RateLimit),
                ..
            }
        ));
    }

    #[test]
    fn empty_reply_is_an_error() {
        let raw = r#"{"content":[],"stop_reason":"refusal"}"#;
        assert!(parse_chat_response(ApiVendor::Anthropic, raw).is_err());
    }

    #[test]
    fn classify_api_error_maps_known_kinds() {
        assert_eq!(
            classify_api_error(Some("invalid_api_key")),
            Some(ProviderErrorKind::Auth)
        );
        assert_eq!(
            classify_api_error(Some("insufficient_quota")),
            Some(ProviderErrorKind::Quota)
        );
        assert_eq!(
            classify_api_error(Some("not_found_error")),
            Some(ProviderErrorKind::ModelNotFound)
        );
        assert_eq!(
            classify_api_error(Some("overloaded_error")),
            Some(ProviderErrorKind::Overloaded)
        );
        assert_eq!(classify_api_error(Some("something_else")), None);
        assert_eq!(classify_api_error(None), None);
    }

    #[test]
    fn retryable_covers_transient_errors_only() {
        let overloaded = r#"{"error":{"type":"overloaded_error","message":"busy"}}"#;
        let err = parse_chat_response(ApiVendor::Anthropic, overloaded).unwrap_err();
        assert!(is_retryable(&err), "overload should retry");

        let rate = r#"{"error":{"type":"rate_limit_error","message":"slow"}}"#;
        let err = parse_chat_response(ApiVendor::Anthropic, rate).unwrap_err();
        assert!(is_retryable(&err), "rate limit should retry");

        let auth = r#"{"error":{"type":"authentication_error","message":"bad key"}}"#;
        let err = parse_chat_response(ApiVendor::Anthropic, auth).unwrap_err();
        assert!(!is_retryable(&err), "auth must not retry");
    }

    #[test]
    fn curl_escape_handles_quotes_and_backslashes() {
        assert_eq!(curl_escape(r#"a"b\c"#), r#"a\"b\\c"#);
    }

    /// A skill-running provider stub so the SplitProvider's delegation can be
    /// checked without touching the network.
    struct StubResponder;

    impl Provider for StubResponder {
        fn respond(
            &self,
            _platform: &str,
            _model: &str,
            _skill: &SkillRef<'_>,
            _messages: &[Message],
            _session: Option<&str>,
        ) -> Result<AssistantTurn> {
            Ok(AssistantTurn {
                message: "stub reply".to_string(),
                ..Default::default()
            })
        }

        fn simulate_user(
            &self,
            _model: &str,
            _persona: &str,
            _messages: &[Message],
        ) -> Result<UserTurn> {
            unreachable!("split provider routes user simulation to the judge")
        }

        fn judge(
            &self,
            _model: &str,
            _query: &JudgeQuery<'_>,
            _messages: &[Message],
        ) -> Result<JudgeVerdict> {
            unreachable!("split provider routes judging to the judge")
        }

        fn supports_resume(&self, platform: &str) -> bool {
            platform == "claude-code"
        }
    }

    #[test]
    fn split_provider_delegates_respond_and_resume() {
        let split = SplitProvider::new(
            Box::new(StubResponder),
            ApiJudgeProvider::new(&api_config(ApiVendor::Anthropic)),
        );
        // respond + supports_resume go to the responder...
        assert!(split.supports_resume("claude-code"));
        assert!(!split.supports_resume("codex"));
        let skill = SkillRef {
            name: "s",
            dir: "/tmp/s",
            delivery: SkillDelivery::InForce {
                instructions: "do things",
            },
        };
        let turn = split
            .respond("claude-code", "m", &skill, &[], None)
            .unwrap();
        assert_eq!(turn.message, "stub reply");
    }

    #[test]
    fn api_judge_does_not_run_skills() {
        let provider = ApiJudgeProvider::new(&api_config(ApiVendor::Anthropic));
        let skill = SkillRef {
            name: "s",
            dir: "/tmp/s",
            delivery: SkillDelivery::InForce { instructions: "x" },
        };
        assert!(provider.respond("p", "m", &skill, &[], None).is_err());
    }

    // Subprocess-driven coverage: these spawn small shell scripts standing in
    // for the provider command / oneharness / curl, so the actual process
    // plumbing (`CommandProvider::call`, `OneharnessProvider::run`,
    // `ApiJudgeProvider::run_curl`/`exec_curl`/`write_curl_config`) is exercised
    // end to end without any network. Unix-only; the whole crate ships to a
    // Linux/macOS matrix (see AGENTS.md "Stack and composition").

    #[cfg(unix)]
    mod subprocess {
        // `std::io::Write` is already in scope via `super::*` (the module-level
        // `use std::io::Write as _`), so `write_all` resolves without a re-import.
        use super::*;
        use std::os::unix::fs::PermissionsExt as _;
        use std::path::PathBuf;

        /// Write an executable shell script into a unique temp dir and return its
        /// path. Each call gets its own directory so concurrent tests never race.
        fn script(tag: &str, body: &str) -> PathBuf {
            use std::sync::atomic::{AtomicU64, Ordering};
            static N: AtomicU64 = AtomicU64::new(0);
            let dir = std::env::temp_dir().join(format!(
                "skilltest-prov-{}-{tag}-{}",
                std::process::id(),
                N.fetch_add(1, Ordering::Relaxed)
            ));
            std::fs::create_dir_all(&dir).unwrap();
            let path = dir.join("script.sh");
            let mut f = std::fs::File::create(&path).unwrap();
            f.write_all(format!("#!/bin/sh\n{body}").as_bytes())
                .unwrap();
            let mut perms = std::fs::metadata(&path).unwrap().permissions();
            perms.set_mode(0o755);
            std::fs::set_permissions(&path, perms).unwrap();
            path
        }

        fn skill_ref() -> SkillRef<'static> {
            SkillRef {
                name: "greeter",
                dir: "/tmp/greeter",
                delivery: SkillDelivery::InForce {
                    instructions: "Be nice.",
                },
            }
        }

        #[test]
        fn command_provider_respond_parses_response() {
            // Echo a fixed respond payload; ignore stdin.
            let bin = script(
                "respond",
                "cat >/dev/null\necho '{\"message\":\"hi there\",\"done\":true,\
                 \"usage\":{\"input_tokens\":4,\"output_tokens\":2},\"session_id\":\"s1\"}'\n",
            );
            let provider = CommandProvider::new(vec![bin.to_string_lossy().into_owned()]).unwrap();
            let turn = provider
                .respond("demo", "fake", &skill_ref(), &[Message::user("hi")], None)
                .unwrap();
            assert_eq!(turn.message, "hi there");
            assert!(turn.done);
            assert_eq!(turn.session_id.as_deref(), Some("s1"));
            assert_eq!(turn.usage.unwrap().input_tokens, Some(4));
        }

        #[test]
        fn command_provider_user_and_judge_parse_responses() {
            let user_bin = script(
                "user",
                "cat >/dev/null\necho '{\"message\":\"more please\",\"stop\":true}'\n",
            );
            let user_provider =
                CommandProvider::new(vec![user_bin.to_string_lossy().into_owned()]).unwrap();
            let user = user_provider.simulate_user("m", "persona", &[]).unwrap();
            assert_eq!(user.message, "more please");
            assert!(user.stop);

            let judge_bin = script(
                "judge",
                "cat >/dev/null\necho '{\"value\":7.5,\"reason\":\"ok\"}'\n",
            );
            let judge_provider =
                CommandProvider::new(vec![judge_bin.to_string_lossy().into_owned()]).unwrap();
            let query = JudgeQuery {
                kind: JudgeKind::Numeric,
                criterion: "polite",
                scale: Some((0.0, 10.0)),
            };
            let verdict = judge_provider.judge("m", &query, &[]).unwrap();
            assert!(matches!(verdict.value, JudgeValue::Number(v) if (v - 7.5).abs() < 1e-9));
            assert_eq!(verdict.reason, "ok");
        }

        /// The `judge` request a command provider receives on stdin, for `query`.
        fn judge_request_on_the_wire(tag: &str, query: &JudgeQuery<'_>) -> serde_json::Value {
            let bin = script(
                tag,
                "cat > \"$(dirname \"$0\")/request.json\"\n\
                 echo '{\"value\":true,\"reason\":\"ok\"}'\n",
            );
            let provider = CommandProvider::new(vec![bin.to_string_lossy().into_owned()]).unwrap();
            provider.judge("m", query, &[]).unwrap();
            let sent = std::fs::read_to_string(bin.with_file_name("request.json")).unwrap();
            serde_json::from_str(&sent).unwrap()
        }

        #[test]
        fn command_provider_judge_request_carries_only_the_supplied_scale() {
            // Third-party providers read this wire: a query with no scale sends no
            // bounds (the provider owns its default), and supplied bounds arrive
            // as given, whatever the kind.
            for kind in [JudgeKind::Boolean, JudgeKind::Numeric] {
                let unscaled = judge_request_on_the_wire(
                    "judge-unscaled",
                    &JudgeQuery {
                        kind,
                        criterion: "polite",
                        scale: None,
                    },
                );
                assert_eq!(unscaled["op"], "judge");
                assert_eq!(unscaled["kind"], serde_json::to_value(kind).unwrap());
                assert!(
                    unscaled.get("min").is_none() && unscaled.get("max").is_none(),
                    "no scale means no bounds on the wire: {unscaled}"
                );

                let scaled = judge_request_on_the_wire(
                    "judge-scaled",
                    &JudgeQuery {
                        kind,
                        criterion: "polite",
                        scale: Some((2.0, 7.5)),
                    },
                );
                assert_eq!(
                    (scaled["min"].as_f64(), scaled["max"].as_f64()),
                    (Some(2.0), Some(7.5)),
                    "supplied bounds arrive unchanged: {scaled}"
                );
            }
        }

        #[test]
        fn command_provider_surfaces_nonzero_exit() {
            let bin = script("fail", "cat >/dev/null\necho 'boom' 1>&2\nexit 2\n");
            let provider = CommandProvider::new(vec![bin.to_string_lossy().into_owned()]).unwrap();
            let err = provider.simulate_user("m", "p", &[]).unwrap_err();
            let msg = err.to_string();
            assert!(msg.contains("provider exited"), "got: {msg}");
            assert!(msg.contains("boom"), "stderr is surfaced: {msg}");
        }

        #[test]
        fn command_provider_rejects_empty_and_bad_output() {
            let empty = script("empty", "cat >/dev/null\n");
            let provider =
                CommandProvider::new(vec![empty.to_string_lossy().into_owned()]).unwrap();
            assert!(provider
                .judge(
                    "m",
                    &JudgeQuery {
                        kind: JudgeKind::Boolean,
                        criterion: "x",
                        scale: None
                    },
                    &[],
                )
                .unwrap_err()
                .to_string()
                .contains("no output"));

            let garbage = script("garbage", "cat >/dev/null\necho 'not json'\n");
            let provider =
                CommandProvider::new(vec![garbage.to_string_lossy().into_owned()]).unwrap();
            assert!(provider
                .respond("demo", "m", &skill_ref(), &[], None)
                .unwrap_err()
                .to_string()
                .contains("not valid JSON"));
        }

        #[test]
        fn command_provider_reports_missing_binary() {
            let provider =
                CommandProvider::new(vec!["/no/such/skilltest-provider-binary".to_string()])
                    .unwrap();
            let err = provider.simulate_user("m", "p", &[]).unwrap_err();
            assert!(err.to_string().contains("could not run provider"));
        }

        #[test]
        fn command_provider_session_is_threaded_into_request() {
            // The script writes the request it received to a sidecar file so the
            // test can assert the `session` field made it onto the wire.
            let dir =
                std::env::temp_dir().join(format!("skilltest-prov-sess-{}", std::process::id()));
            std::fs::create_dir_all(&dir).unwrap();
            let seen = dir.join("seen.json");
            let bin = script(
                "session",
                &format!(
                    "cat > '{}'\necho '{{\"message\":\"ok\"}}'\n",
                    seen.display()
                ),
            );
            let provider = CommandProvider::new(vec![bin.to_string_lossy().into_owned()]).unwrap();
            provider
                .respond(
                    "demo",
                    "m",
                    &skill_ref(),
                    &[Message::user("hi")],
                    Some("session-xyz"),
                )
                .unwrap();
            let request = std::fs::read_to_string(&seen).unwrap();
            assert!(
                request.contains("\"session\":\"session-xyz\""),
                "got: {request}"
            );
            assert!(request.contains("\"op\":\"respond\""));
        }

        #[test]
        fn command_provider_threads_mocks_and_parses_records() {
            // The script records the request and answers with mock_calls.
            let dir =
                std::env::temp_dir().join(format!("skilltest-prov-mocks-{}", std::process::id()));
            std::fs::create_dir_all(&dir).unwrap();
            let seen = dir.join("seen.json");
            let bin = script(
                "mocks",
                &format!(
                    "cat > '{}'\necho '{{\"message\":\"ok\",\"mock_calls\":[{{\"tool\":\"bash\",                     \"input\":{{\"command\":\"git push\"}},\"action\":\"stub\",\"rule\":0}}]}}'\n",
                    seen.display()
                ),
            );
            let provider = CommandProvider::new(vec![bin.to_string_lossy().into_owned()]).unwrap();
            let rules = serde_json::json!({ "rules": [] });
            let plan = MockPlan {
                rules: Some(&rules),
            };
            let turn = provider
                .respond_with_mocks("demo", "m", &skill_ref(), &[], None, Some(&plan))
                .unwrap();
            let records = turn.mock_calls.expect("channel was on");
            assert_eq!(records.len(), 1);
            assert_eq!(records[0].action, "stub");
            assert_eq!(records[0].rule, Some(0));
            // The request carried the mocks block with the compiled rules.
            let request = std::fs::read_to_string(&seen).unwrap();
            assert!(
                request.contains("\"mocks\":{\"rules\":{\"rules\":[]}}"),
                "got: {request}"
            );
        }

        #[test]
        fn command_provider_ignoring_mocks_is_loud() {
            // A provider that answers without `mock_calls` despite a plan has
            // silently ignored the mocks — that must never pass vacuously.
            let bin = script(
                "mocks-ignored",
                "cat >/dev/null\necho '{\"message\":\"ok\"}'\n",
            );
            let provider = CommandProvider::new(vec![bin.to_string_lossy().into_owned()]).unwrap();
            let plan = MockPlan { rules: None };
            let err = provider
                .respond_with_mocks("demo", "m", &skill_ref(), &[], None, Some(&plan))
                .unwrap_err();
            assert!(
                err.to_string().contains("ignored the request's `mocks`"),
                "{err}"
            );
        }

        #[test]
        fn default_provider_rejects_mocks_loudly() {
            // A Provider impl without mock support (the trait default) must
            // refuse a plan, never silently drop it.
            let plan = MockPlan { rules: None };
            let err = super::StubResponder
                .respond_with_mocks("p", "m", &skill_ref(), &[], None, Some(&plan))
                .unwrap_err();
            assert!(
                err.to_string().contains("does not support tool mocking"),
                "{err}"
            );
            // And with no plan it delegates to the plain respond.
            let turn = super::StubResponder
                .respond_with_mocks("p", "m", &skill_ref(), &[], None, None)
                .unwrap();
            assert_eq!(turn.message, "stub reply");
        }

        #[test]
        fn default_streaming_rejects_mocks_and_delegates_without() {
            // The streaming default mirrors the buffered one: loud on a plan,
            // plain replay otherwise.
            let plan = MockPlan { rules: None };
            let err = super::StubResponder
                .respond_streaming_with_mocks(
                    "p",
                    "m",
                    &skill_ref(),
                    &[],
                    None,
                    Some(&plan),
                    &mut |_| ControlFlow::Continue(()),
                )
                .unwrap_err();
            assert!(err.to_string().contains("does not support tool mocking"));
            let turn = super::StubResponder
                .respond_streaming_with_mocks("p", "m", &skill_ref(), &[], None, None, &mut |_| {
                    ControlFlow::Continue(())
                })
                .unwrap();
            assert_eq!(turn.message, "stub reply");
        }

        #[test]
        fn command_provider_streaming_with_mocks_replays_events() {
            // The command protocol is buffered; its streaming path replays the
            // finished turn's events and still carries the records.
            let bin = script(
                "mocks-stream",
                "cat >/dev/null\necho '{\"message\":\"ok\",\"events\":[{\"kind\":\"tool_call\",\"name\":\"bash\",\"input\":{\"command\":\"ls\"},\"index\":0}],\"mock_calls\":[]}'\n",
            );
            let provider = CommandProvider::new(vec![bin.to_string_lossy().into_owned()]).unwrap();
            let plan = MockPlan { rules: None };
            let mut seen = 0usize;
            let turn = provider
                .respond_streaming_with_mocks(
                    "demo",
                    "m",
                    &skill_ref(),
                    &[],
                    None,
                    Some(&plan),
                    &mut |event| {
                        seen += 1;
                        assert_eq!(event.name.as_deref(), Some("bash"));
                        ControlFlow::Break(())
                    },
                )
                .unwrap();
            assert_eq!(seen, 1);
            assert_eq!(turn.mock_calls, Some(Vec::new()));
        }

        /// A fixed, easily-asserted history directory for the fake-oneharness
        /// tests. Nothing is actually written there — the fake echoes JSON — so a
        /// constant string keeps the argv assertions simple.
        const TEST_HISTORY_DIR: &str = "/tmp/skilltest-test-history";

        fn oh_provider(bin: PathBuf) -> OneharnessProvider {
            oh_provider_cfg(bin, true)
        }

        fn oh_provider_cfg(bin: PathBuf, history: bool) -> OneharnessProvider {
            OneharnessProvider::new(&OneharnessConfig {
                bin: bin.to_string_lossy().into_owned(),
                judge_harness: "claude-code".to_string(),
                timeout_secs: 30,
                history,
                history_dir: Some(TEST_HISTORY_DIR.to_string()),
                ..Default::default()
            })
        }

        #[test]
        fn oneharness_respond_extracts_text_and_session() {
            let bin = script(
                "oh-ok",
                "cat >/dev/null\necho '{\"results\":[{\"status\":\"ok\",\
                 \"text\":\"  hello back  \",\"session_id\":\"oh1\",\
                 \"usage\":{\"input_tokens\":5}}]}'\n",
            );
            let turn = oh_provider(bin)
                .respond(
                    "claude-code",
                    "sonnet",
                    &skill_ref(),
                    &[Message::user("hi")],
                    None,
                )
                .unwrap();
            assert_eq!(turn.message, "hello back");
            assert_eq!(turn.session_id.as_deref(), Some("oh1"));
            assert_eq!(turn.usage.unwrap().input_tokens, Some(5));
            assert!(turn.events.is_empty());
        }

        #[test]
        fn oneharness_respond_surfaces_normalized_events() {
            // oneharness `--events` populates a per-result `events` array; the
            // provider lifts it onto the assistant turn so consumers can analyze
            // what the skill did.
            let bin = script(
                "oh-events",
                "cat >/dev/null\necho '{\"results\":[{\"status\":\"ok\",\
                 \"text\":\"done\",\"events\":[{\"kind\":\"tool_call\",\"name\":\"bash\",\
                 \"input\":{\"command\":\"git commit -m x\"},\"output\":\"ok\",\"index\":0}]}]}'\n",
            );
            let turn = oh_provider(bin)
                .respond(
                    "claude-code",
                    "sonnet",
                    &skill_ref(),
                    &[Message::user("hi")],
                    None,
                )
                .unwrap();
            assert_eq!(turn.events.len(), 1);
            assert_eq!(turn.events[0].kind, ToolEventKind::ToolCall);
            assert_eq!(turn.events[0].name.as_deref(), Some("bash"));
            assert_eq!(
                turn.events[0].input,
                Some(serde_json::json!({"command": "git commit -m x"}))
            );
            assert_eq!(turn.events[0].output.as_deref(), Some("ok"));
        }

        #[test]
        fn oneharness_respond_keeps_only_tool_activity() {
            // oneharness v0.19+ also reports the agent's own text (`message`) and
            // its `reasoning` as events, numbered with the tool events; a turn
            // carries only the tool activity, in order, at its original index.
            let bin = script(
                "oh-events-kinds",
                "cat >/dev/null\necho '{\"results\":[{\"status\":\"ok\",\"text\":\"done\",\"events\":[\
                 {\"kind\":\"reasoning\",\"output\":\"plan\",\"index\":0},\
                 {\"kind\":\"message\",\"output\":\"running ls\",\"index\":1},\
                 {\"kind\":\"tool_call\",\"name\":\"bash\",\"input\":{\"command\":\"ls\"},\"index\":2},\
                 {\"kind\":\"tool_result\",\"name\":\"bash\",\"output\":\"a\",\"index\":3},\
                 {\"kind\":\"message\",\"output\":\"done\",\"index\":4}]}]}'\n",
            );
            let turn = oh_provider(bin)
                .respond(
                    "claude-code",
                    "sonnet",
                    &skill_ref(),
                    &[Message::user("hi")],
                    None,
                )
                .unwrap();
            let kept: Vec<(&str, usize)> = turn
                .events
                .iter()
                .map(|e| (e.kind.as_str(), e.index))
                .collect();
            assert_eq!(kept, [("tool_call", 2), ("tool_result", 3)]);
            assert_eq!(turn.message, "done");
        }

        #[test]
        fn oneharness_respond_with_only_prose_events_carries_none() {
            // A turn that only wrote text and reasoning took no action, so it
            // carries no events at all, the same as a harness with no transcript.
            let bin = script(
                "oh-events-prose",
                "cat >/dev/null\necho '{\"results\":[{\"status\":\"ok\",\"text\":\"hi\",\"events\":[\
                 {\"kind\":\"reasoning\",\"output\":\"plan\",\"index\":0},\
                 {\"kind\":\"message\",\"output\":\"hi\",\"index\":1}]}]}'\n",
            );
            let turn = oh_provider(bin)
                .respond(
                    "claude-code",
                    "sonnet",
                    &skill_ref(),
                    &[Message::user("hi")],
                    None,
                )
                .unwrap();
            assert!(turn.events.is_empty(), "{:?}", turn.events);
            assert_eq!(turn.message, "hi");
        }

        #[test]
        fn oneharness_stream_forwards_only_tool_activity() {
            // The live sink sees no `message`/`reasoning` event either, so a
            // short-circuiting consumer is never asked to judge prose.
            let bin = script(
                "oh-stream-kinds",
                "cat >/dev/null\n\
                 printf '%s\\n' '{\"type\":\"event\",\"event\":{\"kind\":\"reasoning\",\
                 \"output\":\"plan\",\"index\":0}}'\n\
                 printf '%s\\n' '{\"type\":\"event\",\"event\":{\"kind\":\"tool_call\",\
                 \"name\":\"bash\",\"input\":{\"command\":\"ls\"},\"index\":1}}'\n\
                 printf '%s\\n' '{\"type\":\"event\",\"event\":{\"kind\":\"message\",\
                 \"output\":\"done\",\"index\":2}}'\n\
                 printf '%s\\n' '{\"type\":\"result\",\"report\":{\"results\":[{\"status\":\"ok\",\
                 \"text\":\"done\"}]}}'\n",
            );
            let mut seen = Vec::new();
            let turn = oh_provider(bin)
                .respond_streaming(
                    "claude-code",
                    "sonnet",
                    &skill_ref(),
                    &[Message::user("hi")],
                    None,
                    &mut |event| {
                        seen.push(event.kind);
                        ControlFlow::Continue(())
                    },
                )
                .unwrap();
            assert_eq!(seen, [ToolEventKind::ToolCall]);
            assert_eq!(turn.events.len(), 1);
            assert_eq!(turn.events[0].index, 1);
        }

        const SEALED_REPORT: &str = r#"{"results":[{"status":"ok","domain":"d","text_chars":12,"events":[{"kind":"tool_call","index":0,"category":"shell","chars":9}]}]}"#;

        /// A `oneharness` standing in for a sealed run: `run` prints the
        /// sealed report (or, with `stream`, a sealed stream) and appends
        /// `pointer` to the `--history-pointer-file` it was handed; `history
        /// show` records its argv and prints `history`, or fails with
        /// `show_exit`.
        fn sealed_oneharness(
            tag: &str,
            pointer: &str,
            history: &str,
            show_exit: Option<i32>,
            stream: bool,
        ) -> PathBuf {
            let bin = script(
                tag,
                "dir=\"$(dirname \"$0\")\"\n\
                 if [ \"$1\" = history ]; then\n\
                   printf '%s\\n' \"$*\" > \"$dir/show-argv\"\n\
                   if [ -f \"$dir/show-exit\" ]; then\n\
                     echo 'oneharness: confidentiality domain operation failed' >&2\n\
                     exit \"$(cat \"$dir/show-exit\")\"\n\
                   fi\n\
                   cat \"$dir/history.jsonl\"\n\
                   exit 0\n\
                 fi\n\
                 cat >/dev/null\n\
                 prev=''\n\
                 for arg in \"$@\"; do\n\
                   [ \"$prev\" = --history-pointer-file ] && cat \"$dir/pointer.jsonl\" >> \"$arg\"\n\
                   prev=\"$arg\"\n\
                 done\n\
                 cat \"$dir/report\"\n",
            );
            let dir = bin.parent().unwrap();
            std::fs::write(dir.join("pointer.jsonl"), pointer).unwrap();
            std::fs::write(dir.join("history.jsonl"), history).unwrap();
            if let Some(code) = show_exit {
                std::fs::write(dir.join("show-exit"), code.to_string()).unwrap();
            }
            let report = if stream {
                format!(
                    "{{\"type\":\"event\",\"event\":{{\"kind\":\"tool_call\",\"index\":0}}}}\n\
                     {{\"type\":\"result\",\"report\":{SEALED_REPORT}}}\n"
                )
            } else {
                format!("{SEALED_REPORT}\n")
            };
            std::fs::write(dir.join("report"), report).unwrap();
            bin
        }

        fn sealed_provider(bin: PathBuf) -> OneharnessProvider {
            let mut provider = oh_provider(bin);
            provider.in_domain = true;
            provider
        }

        /// A pointer file naming run `id-1` in domain `d`, after a run of
        /// another domain's and an earlier run of `d`'s.
        const POINTERS: &str = "{\"domain\":\"other\",\"history_id\":\"id-x\"}\n\
             {\"domain\":\"d\",\"history_id\":\"id-0\"}\n\
             {\"domain\":\"d\",\"history_id\":\"id-1\",\"history_file\":\"/live/h.jsonl\"}\n";

        /// The sealed session of a run that replied `sealed reply` after one
        /// tool call, as `history show --domain` prints it.
        const SEALED_HISTORY: &str = "{\"type\":\"run-started\",\"prompt\":\"hi\"}\n\
             {\"type\":\"capture\",\"result\":{}}\n\
             {\"type\":\"run-outcome\",\"report\":{\"results\":[{\"status\":\"ok\",\
             \"domain\":\"d\",\"text\":\"sealed reply\",\"session_id\":\"s9\",\
             \"structured\":{\"value\":true,\"reason\":\"sealed verdict\"},\"schema_valid\":true,\
             \"events\":[{\"kind\":\"tool_call\",\"name\":\"bash\",\
             \"input\":{\"command\":\"ls\"},\"index\":0}]}],\"history_file\":\"/live/h.jsonl\"}}\n";

        #[test]
        fn a_sealed_reply_and_its_tool_activity_are_read_back_from_the_domain() {
            let bin = sealed_oneharness("oh-sealed", POINTERS, SEALED_HISTORY, None, false);
            let turn = sealed_provider(bin.clone())
                .respond(
                    "claude-code",
                    "",
                    &skill_ref(),
                    &[Message::user("hi")],
                    None,
                )
                .unwrap();
            assert_eq!(turn.message, "sealed reply");
            assert_eq!(turn.session_id.as_deref(), Some("s9"));
            assert_eq!(turn.events.len(), 1);
            assert_eq!(turn.events[0].name.as_deref(), Some("bash"));
            assert_eq!(
                turn.events[0].input,
                Some(serde_json::json!({"command": "ls"}))
            );
            assert_eq!(
                turn.history_command.as_deref(),
                Some(format!("{} history show --domain d id-1", bin.display()).as_str())
            );
            let argv = std::fs::read_to_string(bin.with_file_name("show-argv")).unwrap();
            assert_eq!(argv.trim(), "history show --domain d id-1");
        }

        #[test]
        fn a_sealed_judge_verdict_is_read_with_the_roles_configuration() {
            let bin = sealed_oneharness("oh-sealed-judge", POINTERS, SEALED_HISTORY, None, false);
            let mut provider = sealed_provider(bin.clone());
            provider.judge_role = Some(crate::config::OneharnessRoleConfig {
                config: Some("/a.toml".to_string()),
                args: [
                    "--config=/b.toml",
                    "--config",
                    "/c.toml",
                    "--no-config",
                    "--",
                    "--config",
                    "tail",
                ]
                .map(String::from)
                .to_vec(),
            });
            let query = JudgeQuery {
                kind: JudgeKind::Boolean,
                criterion: "c",
                scale: None,
            };
            let verdict = provider.judge("", &query, &[]).unwrap();
            assert!(matches!(verdict.value, JudgeValue::Bool(true)));
            assert_eq!(verdict.reason, "sealed verdict");
            let argv = std::fs::read_to_string(bin.with_file_name("show-argv")).unwrap();
            assert_eq!(
                argv.trim(),
                "history show --domain d id-1 --config /a.toml --config=/b.toml --config /c.toml --no-config"
            );
        }

        #[test]
        fn a_sealed_stream_takes_its_tool_activity_from_the_sealed_record() {
            let bin = sealed_oneharness("oh-sealed-stream", POINTERS, SEALED_HISTORY, None, true);
            let mut streamed = 0;
            let turn = sealed_provider(bin)
                .respond_streaming(
                    "claude-code",
                    "",
                    &skill_ref(),
                    &[Message::user("hi")],
                    None,
                    &mut |_| {
                        streamed += 1;
                        ControlFlow::Continue(())
                    },
                )
                .unwrap();
            // The stream carried the event's classification only...
            assert_eq!(streamed, 1);
            // ...and the turn holds the sealed record's full event.
            assert_eq!(turn.message, "sealed reply");
            assert_eq!(turn.events[0].name.as_deref(), Some("bash"));
        }

        /// The error a sealed respond fails with, given the fake's pointer
        /// lines, sealed history and `history show` exit.
        fn sealed_failure(
            tag: &str,
            in_domain: bool,
            pointer: &str,
            history: &str,
            show_exit: Option<i32>,
        ) -> String {
            let bin = sealed_oneharness(tag, pointer, history, show_exit, false);
            let mut provider = oh_provider(bin);
            provider.in_domain = in_domain;
            provider
                .respond(
                    "claude-code",
                    "",
                    &skill_ref(),
                    &[Message::user("hi")],
                    None,
                )
                .expect_err("a sealed run that cannot be read back must fail")
                .to_string()
        }

        #[test]
        fn a_sealed_run_that_cannot_be_read_back_fails_naming_the_cause() {
            for (tag, in_domain, pointer, history, show_exit, cause) in [
                (
                    "no-pointer",
                    false,
                    POINTERS,
                    SEALED_HISTORY,
                    None,
                    "oneharness named no history id",
                ),
                (
                    "no-line",
                    true,
                    "{\"domain\":\"other\",\"history_id\":\"id-x\"}\n",
                    SEALED_HISTORY,
                    None,
                    "oneharness named no history id",
                ),
                (
                    "bad-pointer",
                    true,
                    "{\"domain\":\"d\"}\n",
                    SEALED_HISTORY,
                    None,
                    "could not parse a oneharness history pointer line",
                ),
                (
                    "show-fails",
                    true,
                    POINTERS,
                    SEALED_HISTORY,
                    Some(2),
                    "`oneharness history show --domain` exited",
                ),
                (
                    "not-json",
                    true,
                    POINTERS,
                    "garbage\n",
                    None,
                    "a history line is not a well-formed record",
                ),
                (
                    "outcome-without-report",
                    true,
                    POINTERS,
                    "{\"type\":\"run-outcome\"}\n",
                    None,
                    "a history line is not a well-formed record",
                ),
                (
                    "no-outcome",
                    true,
                    POINTERS,
                    "{\"type\":\"run-started\"}\n",
                    None,
                    "its history holds no run outcome",
                ),
                (
                    "bad-report",
                    true,
                    POINTERS,
                    "{\"type\":\"run-outcome\",\"report\":{\"results\":7}}\n",
                    None,
                    "its run report could not be parsed",
                ),
                (
                    "run-error",
                    true,
                    POINTERS,
                    "{\"type\":\"error\",\"error\":\"Sandbox refused\"}\n",
                    None,
                    "sealed run `id-1` in confidentiality domain `d` failed: Sandbox refused",
                ),
            ] {
                let error = sealed_failure(
                    &format!("oh-sealed-{tag}"),
                    in_domain,
                    pointer,
                    history,
                    show_exit,
                );
                assert!(error.contains(cause), "{tag}: {error}");
                if tag != "run-error" && !tag.ends_with("pointer") && tag != "no-line" {
                    assert!(
                        error.contains(
                            "could not read sealed run `id-1` back from confidentiality domain `d`"
                        ),
                        "{tag}: {error}"
                    );
                }
            }
        }

        #[test]
        fn a_sealed_run_refused_before_any_harness_began_keeps_its_classified_failure() {
            // No harness began, so no history id was named: the sealed report's
            // own classification is the failure.
            let bin = script(
                "oh-sealed-refused",
                "cat >/dev/null\n\
                 echo '{\"results\":[{\"status\":\"skipped\",\"domain\":\"d\",\
                 \"failure_kind\":\"auth\"}]}'\n\
                 exit 1\n",
            );
            let error = sealed_provider(bin)
                .respond(
                    "claude-code",
                    "",
                    &skill_ref(),
                    &[Message::user("hi")],
                    None,
                )
                .unwrap_err();
            assert!(
                matches!(
                    &error,
                    Error::Provider {
                        kind: Some(ProviderErrorKind::Auth),
                        ..
                    }
                ),
                "{error:?}"
            );
        }

        #[test]
        fn oneharness_stream_falls_back_to_the_results_tool_activity() {
            // Every streamed event was prose, so none survived; the turn falls
            // back to the result's events, filtered the same way.
            let bin = script(
                "oh-stream-fallback-kinds",
                "cat >/dev/null\n\
                 printf '%s\\n' '{\"type\":\"event\",\"event\":{\"kind\":\"message\",\
                 \"output\":\"hi\",\"index\":0}}'\n\
                 printf '%s\\n' '{\"type\":\"result\",\"report\":{\"results\":[{\"status\":\"ok\",\
                 \"text\":\"done\",\"events\":[{\"kind\":\"message\",\"output\":\"hi\",\"index\":0},\
                 {\"kind\":\"tool_call\",\"name\":\"bash\",\"index\":1}]}]}}'\n",
            );
            let turn = oh_provider(bin)
                .respond_streaming(
                    "claude-code",
                    "sonnet",
                    &skill_ref(),
                    &[Message::user("hi")],
                    None,
                    &mut |_| ControlFlow::Continue(()),
                )
                .unwrap();
            assert_eq!(turn.events.len(), 1);
            assert_eq!(turn.events[0].kind, ToolEventKind::ToolCall);
        }

        #[test]
        fn oneharness_respond_events_absent_is_empty_not_error() {
            // A harness that exposes no tool transcript yields no `events`; the
            // turn simply carries an empty list (never an error).
            let bin = script(
                "oh-noevents",
                "cat >/dev/null\necho '{\"results\":[{\"status\":\"ok\",\"text\":\"hi\"}]}'\n",
            );
            let turn = oh_provider(bin)
                .respond("goose", "m", &skill_ref(), &[Message::user("hi")], None)
                .unwrap();
            assert!(turn.events.is_empty());
        }

        #[test]
        fn oneharness_stream_forwards_events_then_parses_the_result() {
            // `oneharness run --stream` emits one NDJSON `{"type":"event",…}` line
            // per tool event, then a terminal `{"type":"result","report":{…}}`.
            // `respond_streaming` forwards each event live and returns the turn
            // parsed from the result.
            let bin = script(
                "oh-stream",
                "cat >/dev/null\n\
                 printf '%s\\n' '{\"type\":\"event\",\"event\":{\"kind\":\"tool_call\",\
                 \"name\":\"bash\",\"input\":{\"command\":\"ls\"},\"index\":0}}'\n\
                 printf '%s\\n' '{\"type\":\"result\",\"report\":{\"results\":[{\"status\":\"ok\",\
                 \"text\":\"  done  \",\"session_id\":\"s1\",\"usage\":{\"input_tokens\":7}}]}}'\n",
            );
            let mut seen = Vec::new();
            let turn = oh_provider(bin)
                .respond_streaming(
                    "claude-code",
                    "sonnet",
                    &skill_ref(),
                    &[Message::user("hi")],
                    None,
                    &mut |event| {
                        seen.push(event.name.clone());
                        ControlFlow::Continue(())
                    },
                )
                .unwrap();
            // The event was forwarded live, and the result was parsed for the turn.
            assert_eq!(seen, vec![Some("bash".to_string())]);
            assert_eq!(turn.message, "done");
            assert_eq!(turn.session_id.as_deref(), Some("s1"));
            assert_eq!(turn.usage.unwrap().input_tokens, Some(7));
            assert_eq!(turn.events.len(), 1);
            assert_eq!(turn.events[0].name.as_deref(), Some("bash"));
        }

        #[test]
        fn oneharness_stream_short_circuits_on_break() {
            // The sink breaks on the first event; the oneharness child is killed
            // and the later events/result are never delivered. The turn carries
            // only the events seen before the abort.
            let bin = script(
                "oh-stream-abort",
                "cat >/dev/null\n\
                 printf '%s\\n' '{\"type\":\"event\",\"event\":{\"kind\":\"tool_call\",\
                 \"name\":\"rm\",\"input\":{\"command\":\"rm -rf /\"},\"index\":0}}'\n\
                 printf '%s\\n' '{\"type\":\"event\",\"event\":{\"kind\":\"tool_call\",\
                 \"name\":\"bash\",\"input\":{\"command\":\"ls\"},\"index\":1}}'\n\
                 printf '%s\\n' '{\"type\":\"result\",\"report\":{\"results\":[{\"status\":\"ok\",\
                 \"text\":\"done\"}]}}'\n",
            );
            let mut seen = 0usize;
            let turn = oh_provider(bin)
                .respond_streaming(
                    "claude-code",
                    "sonnet",
                    &skill_ref(),
                    &[Message::user("hi")],
                    None,
                    &mut |event| {
                        seen += 1;
                        assert_eq!(event.name.as_deref(), Some("rm"));
                        ControlFlow::Break(())
                    },
                )
                .unwrap();
            assert_eq!(seen, 1, "aborted after the first event");
            assert_eq!(turn.events.len(), 1);
            assert_eq!(turn.events[0].name.as_deref(), Some("rm"));
            // Torn off before the result line, so no reply text.
            assert!(turn.message.is_empty());
        }

        #[test]
        fn oneharness_stream_errors_when_no_result_line() {
            // A stream that ends without a terminal `result` line is a protocol
            // error (distinct from a deliberate abort).
            let bin = script(
                "oh-stream-noresult",
                "cat >/dev/null\n\
                 printf '%s\\n' '{\"type\":\"event\",\"event\":{\"kind\":\"tool_call\",\
                 \"name\":\"bash\",\"input\":{},\"index\":0}}'\n",
            );
            let err = oh_provider(bin)
                .respond_streaming(
                    "claude-code",
                    "sonnet",
                    &skill_ref(),
                    &[Message::user("hi")],
                    None,
                    &mut |_| ControlFlow::Continue(()),
                )
                .unwrap_err();
            assert!(
                matches!(err, Error::Provider { .. }),
                "expected a provider error, got: {err:?}"
            );
        }

        #[test]
        fn oneharness_buffered_run_passes_events_and_omits_mode() {
            // The buffered path uses `--compact --events` and — deliberately —
            // passes no `--mode` (oneharness's default applies).
            let bin = script(
                "oh-args",
                "d=$(dirname \"$0\"); printf '%s\\n' \"$@\" > \"$d/args\"\n\
                 cat >/dev/null\necho '{\"results\":[{\"status\":\"ok\",\"text\":\"hi\"}]}'\n",
            );
            let dir = bin.parent().unwrap().to_path_buf();
            oh_provider(bin)
                .respond(
                    "claude-code",
                    "sonnet",
                    &skill_ref(),
                    &[Message::user("hi")],
                    None,
                )
                .unwrap();
            let args: Vec<String> = std::fs::read_to_string(dir.join("args"))
                .unwrap()
                .lines()
                .map(str::to_string)
                .collect();
            assert!(args.iter().any(|a| a == "--events"), "got: {args:?}");
            assert!(args.iter().any(|a| a == "--compact"), "got: {args:?}");
            assert!(!args.iter().any(|a| a == "--mode"), "got: {args:?}");
            assert!(!args.iter().any(|a| a == "--stream"), "got: {args:?}");
            assert!(!args.iter().any(|a| a == "--format"), "got: {args:?}");
        }

        #[test]
        fn oneharness_stream_run_passes_stream_and_omits_mode() {
            // The streaming path uses `--stream --format json --events` (the
            // format named, not defaulted) and — like the buffered path —
            // passes no `--mode`.
            let bin = script(
                "oh-args-stream",
                "d=$(dirname \"$0\"); printf '%s\\n' \"$@\" > \"$d/args\"\n\
                 cat >/dev/null\n\
                 printf '%s\\n' '{\"type\":\"result\",\"report\":{\"results\":[{\"status\":\"ok\",\
                 \"text\":\"hi\"}]}}'\n",
            );
            let dir = bin.parent().unwrap().to_path_buf();
            oh_provider(bin)
                .respond_streaming(
                    "claude-code",
                    "sonnet",
                    &skill_ref(),
                    &[Message::user("hi")],
                    None,
                    &mut |_| ControlFlow::Continue(()),
                )
                .unwrap();
            let args: Vec<String> = std::fs::read_to_string(dir.join("args"))
                .unwrap()
                .lines()
                .map(str::to_string)
                .collect();
            assert!(args.iter().any(|a| a == "--stream"), "got: {args:?}");
            assert!(
                args.windows(2).any(|w| w == ["--format", "json"]),
                "the stream format is explicit: {args:?}"
            );
            assert!(args.iter().any(|a| a == "--events"), "got: {args:?}");
            assert!(!args.iter().any(|a| a == "--mode"), "got: {args:?}");
            assert!(!args.iter().any(|a| a == "--compact"), "got: {args:?}");
        }

        /// Split a whitespace-free argv dump (one arg per line) into a vector.
        fn argv_lines(path: &std::path::Path) -> Vec<String> {
            std::fs::read_to_string(path)
                .unwrap()
                .lines()
                .map(str::to_string)
                .collect()
        }

        #[test]
        fn oneharness_respond_records_history_and_surfaces_command() {
            // The fake oneharness dumps its argv and echoes a `history_file`,
            // standing in for a recorded session. The provider must pass
            // --history/--history-dir/--history-name and turn the confirmed
            // history_file into a runnable `history show` command.
            let bin = script(
                "oh-history",
                "d=$(dirname \"$0\"); printf '%s\\n' \"$@\" > \"$d/args\"\n\
                 cat >/dev/null\n\
                 echo '{\"results\":[{\"status\":\"ok\",\"text\":\"hi\"}],\
                 \"history_file\":\"/tmp/skilltest-test-history/p/s.jsonl\"}'\n",
            );
            let dir = bin.parent().unwrap().to_path_buf();
            let turn = oh_provider(bin)
                .respond(
                    "claude-code",
                    "sonnet",
                    &skill_ref(),
                    &[Message::user("Greet Dr. Smith")],
                    None,
                )
                .unwrap();
            let args = argv_lines(&dir.join("args"));
            assert!(args.iter().any(|a| a == "--history"), "got: {args:?}");
            // --history-dir and --history-name are passed as flag/value pairs.
            let hd = args
                .iter()
                .position(|a| a == "--history-dir")
                .expect("--history-dir");
            assert_eq!(args[hd + 1], TEST_HISTORY_DIR);
            let hn = args
                .iter()
                .position(|a| a == "--history-name")
                .expect("--history-name");
            assert!(
                args[hn + 1].starts_with("skilltest-claude-code-sonnet-greet-dr-smith-"),
                "name: {}",
                args[hn + 1]
            );
            // The surfaced command replays exactly that session — same name, same
            // dir — so it is directly runnable.
            let cmd = turn.history_command.expect("history recorded");
            assert!(
                cmd.contains(&format!("history show {}", args[hn + 1])),
                "cmd: {cmd}"
            );
            assert!(
                cmd.contains(&format!("--history-dir {TEST_HISTORY_DIR}")),
                "cmd: {cmd}"
            );
        }

        #[test]
        fn oneharness_history_command_absent_when_not_recorded() {
            // History is requested (the flags go out), but oneharness reports no
            // `history_file` (e.g. an older build) — so no command is surfaced,
            // rather than one that would resolve to nothing.
            let bin = script(
                "oh-history-none",
                "d=$(dirname \"$0\"); printf '%s\\n' \"$@\" > \"$d/args\"\n\
                 cat >/dev/null\necho '{\"results\":[{\"status\":\"ok\",\"text\":\"hi\"}]}'\n",
            );
            let dir = bin.parent().unwrap().to_path_buf();
            let turn = oh_provider(bin)
                .respond(
                    "claude-code",
                    "sonnet",
                    &skill_ref(),
                    &[Message::user("hi")],
                    None,
                )
                .unwrap();
            assert!(
                std::fs::read_to_string(dir.join("args"))
                    .unwrap()
                    .contains("--history"),
                "flags were still requested"
            );
            assert!(
                turn.history_command.is_none(),
                "no confirmed session → no command"
            );
        }

        #[test]
        fn oneharness_history_disabled_omits_flags_and_command() {
            // With recording off, no history flags are passed and no command is
            // surfaced — even if the ambient oneharness emitted a history_file.
            let bin = script(
                "oh-history-off",
                "d=$(dirname \"$0\"); printf '%s\\n' \"$@\" > \"$d/args\"\n\
                 cat >/dev/null\n\
                 echo '{\"results\":[{\"status\":\"ok\",\"text\":\"hi\"}],\
                 \"history_file\":\"/x/s.jsonl\"}'\n",
            );
            let dir = bin.parent().unwrap().to_path_buf();
            let turn = oh_provider_cfg(bin, false)
                .respond(
                    "claude-code",
                    "sonnet",
                    &skill_ref(),
                    &[Message::user("hi")],
                    None,
                )
                .unwrap();
            assert!(
                !std::fs::read_to_string(dir.join("args"))
                    .unwrap()
                    .contains("--history"),
                "history was disabled"
            );
            assert!(turn.history_command.is_none());
        }

        #[test]
        fn oneharness_judge_and_user_runs_are_never_recorded() {
            // Only the skill under test is recorded; the judge / simulated-user
            // calls must carry no history flags.
            let bin = script(
                "oh-history-judge",
                "d=$(dirname \"$0\"); printf '%s\\n' \"$@\" > \"$d/args\"\n\
                 cat >/dev/null\necho '{\"results\":[{\"status\":\"ok\",\
                 \"text\":\"{\\\"value\\\": true, \\\"reason\\\": \\\"ok\\\"}\"}]}'\n",
            );
            let dir = bin.parent().unwrap().to_path_buf();
            let query = JudgeQuery {
                kind: JudgeKind::Boolean,
                criterion: "polite",
                scale: None,
            };
            oh_provider(bin).judge("m", &query, &[]).unwrap();
            assert!(
                !std::fs::read_to_string(dir.join("args"))
                    .unwrap()
                    .contains("--history"),
                "the judge run must not be recorded"
            );
        }

        #[test]
        fn oneharness_stream_records_history() {
            let bin = script(
                "oh-history-stream",
                "d=$(dirname \"$0\"); printf '%s\\n' \"$@\" > \"$d/args\"\n\
                 cat >/dev/null\n\
                 printf '%s\\n' '{\"type\":\"result\",\"report\":{\"results\":[{\"status\":\"ok\",\
                 \"text\":\"hi\"}],\"history_file\":\"/tmp/skilltest-test-history/p/s.jsonl\"}}'\n",
            );
            let dir = bin.parent().unwrap().to_path_buf();
            let turn = oh_provider(bin)
                .respond_streaming(
                    "claude-code",
                    "sonnet",
                    &skill_ref(),
                    &[Message::user("hi")],
                    None,
                    &mut |_| ControlFlow::Continue(()),
                )
                .unwrap();
            assert!(
                std::fs::read_to_string(dir.join("args"))
                    .unwrap()
                    .contains("--history"),
                "the streaming skill run is recorded"
            );
            assert!(turn.history_command.is_some());
        }

        #[test]
        fn oneharness_falls_back_to_stdout_when_text_null() {
            let bin = script(
                "oh-fallback",
                "cat >/dev/null\necho '{\"results\":[{\"status\":\"ok\",\
                 \"stdout\":\"raw reply\"}]}'\n",
            );
            let user = oh_provider(bin).simulate_user("m", "persona", &[]).unwrap();
            assert_eq!(user.message, "raw reply");
        }

        #[test]
        fn oneharness_judge_parses_verdict() {
            let bin = script(
                "oh-judge",
                "cat >/dev/null\necho '{\"results\":[{\"status\":\"ok\",\
                 \"text\":\"{\\\"value\\\": true, \\\"reason\\\": \\\"good\\\"}\"}]}'\n",
            );
            let query = JudgeQuery {
                kind: JudgeKind::Boolean,
                criterion: "polite",
                scale: None,
            };
            let verdict = oh_provider(bin).judge("m", &query, &[]).unwrap();
            assert!(matches!(verdict.value, JudgeValue::Bool(true)));
            assert_eq!(verdict.reason, "good");
        }

        #[test]
        fn oneharness_classifies_failure_kind() {
            let bin = script(
                "oh-auth",
                "cat >/dev/null\necho '{\"results\":[{\"status\":\"nonzero\",\
                 \"failure_kind\":\"auth\",\"error\":\"no creds\"}]}'\n",
            );
            let err = oh_provider(bin)
                .respond("claude-code", "m", &skill_ref(), &[], None)
                .unwrap_err();
            assert!(matches!(
                err,
                Error::Provider {
                    kind: Some(ProviderErrorKind::Auth),
                    ..
                }
            ));
        }

        #[test]
        fn oneharness_classifies_timeout_status_without_failure_kind() {
            // oneharness reports a deadline as `status: "timeout"` with no
            // `failure_kind`. skilltest still classifies it structurally, so the
            // consuming SDK sees a Timeout kind rather than only the word
            // "timeout" in the message.
            let bin = script(
                "oh-err",
                "cat >/dev/null\necho '{\"results\":[{\"status\":\"timeout\",\
                 \"stderr\":\"deadline\"}]}'\n",
            );
            let err = oh_provider(bin).simulate_user("m", "p", &[]).unwrap_err();
            let msg = err.to_string();
            assert!(msg.contains("harness run failed"), "got: {msg}");
            assert!(msg.contains("deadline"));
            assert!(matches!(
                err,
                Error::Provider {
                    kind: Some(ProviderErrorKind::Timeout),
                    ..
                }
            ));
        }

        #[test]
        fn oneharness_failure_without_classifiable_signal_is_unclassified() {
            // A non-`ok` status skilltest can't map (no `failure_kind`, an
            // unrecognized status) stays an unclassified provider error — kind
            // `None`, distinct from the `Other` catch-all.
            let bin = script(
                "oh-plain",
                "cat >/dev/null\necho '{\"results\":[{\"status\":\"nonzero\",\
                 \"error\":\"something broke\"}]}'\n",
            );
            let err = oh_provider(bin)
                .respond("claude-code", "m", &skill_ref(), &[], None)
                .unwrap_err();
            assert!(matches!(err, Error::Provider { kind: None, .. }));
            assert!(err.to_string().contains("something broke"));
        }

        #[test]
        fn oneharness_errors_on_unparseable_output_and_no_results() {
            let garbage = script(
                "oh-garbage",
                "cat >/dev/null\necho 'not json' 1>&2\necho 'x'\n",
            );
            assert!(oh_provider(garbage)
                .simulate_user("m", "p", &[])
                .unwrap_err()
                .to_string()
                .contains("could not parse oneharness output"));

            let empty = script("oh-empty", "cat >/dev/null\necho '{\"results\":[]}'\n");
            assert!(oh_provider(empty)
                .simulate_user("m", "p", &[])
                .unwrap_err()
                .to_string()
                .contains("no results"));
        }

        #[test]
        fn oneharness_errors_when_no_text_or_stdout() {
            let bin = script(
                "oh-silent",
                "cat >/dev/null\necho '{\"results\":[{\"status\":\"ok\"}]}'\n",
            );
            assert!(oh_provider(bin)
                .respond("claude-code", "m", &skill_ref(), &[], None)
                .unwrap_err()
                .to_string()
                .contains("neither extractable text nor stdout"));
        }

        #[test]
        fn oneharness_respond_resume_sends_only_latest_message() {
            // Capture the prompt (stdin) and the argv to assert resume behavior:
            // with a session, only the last user message is sent and --resume is
            // forwarded; without, the whole transcript is inlined.
            let dir =
                std::env::temp_dir().join(format!("skilltest-oh-resume-{}", std::process::id()));
            std::fs::create_dir_all(&dir).unwrap();
            let prompt_file = dir.join("prompt.txt");
            let argv_file = dir.join("argv.txt");
            let bin = script(
                "oh-resume",
                &format!(
                    "echo \"$@\" > '{}'\ncat > '{}'\necho '{{\"results\":[{{\"status\":\"ok\",\"text\":\"ok\"}}]}}'\n",
                    argv_file.display(),
                    prompt_file.display(),
                ),
            );
            let messages = [
                Message::user("first"),
                Message::assistant("reply"),
                Message::user("second"),
            ];
            oh_provider(bin.clone())
                .respond(
                    "claude-code",
                    "sonnet",
                    &skill_ref(),
                    &messages,
                    Some("sess-1"),
                )
                .unwrap();
            let prompt = std::fs::read_to_string(&prompt_file).unwrap();
            assert_eq!(
                prompt.trim(),
                "second",
                "resume sends only the latest user message"
            );
            let argv = std::fs::read_to_string(&argv_file).unwrap();
            assert!(argv.contains("--resume sess-1"), "argv: {argv}");
            assert!(
                argv.contains("--system"),
                "skill is the system prompt: {argv}"
            );
        }

        #[test]
        fn oneharness_omits_model_flag_when_model_empty() {
            let dir =
                std::env::temp_dir().join(format!("skilltest-oh-model-{}", std::process::id()));
            std::fs::create_dir_all(&dir).unwrap();
            let argv_file = dir.join("argv.txt");
            let bin = script(
                "oh-nomodel",
                &format!(
                    "echo \"$@\" > '{}'\ncat >/dev/null\necho '{{\"results\":[{{\"status\":\"ok\",\"text\":\"ok\"}}]}}'\n",
                    argv_file.display(),
                ),
            );
            oh_provider(bin)
                .respond("cursor", "", &skill_ref(), &[Message::user("hi")], None)
                .unwrap();
            let argv = std::fs::read_to_string(&argv_file).unwrap();
            assert!(
                !argv.contains("--model"),
                "empty model omits the flag: {argv}"
            );
        }

        #[test]
        fn oneharness_reports_missing_binary() {
            let provider = oh_provider(PathBuf::from("/no/such/oneharness-binary"));
            let err = provider
                .respond("claude-code", "m", &skill_ref(), &[], None)
                .unwrap_err();
            assert!(err.to_string().contains("could not run"));
        }

        #[test]
        fn oneharness_respond_with_mocks_passes_flags_and_reads_spy_log() {
            // The fake oneharness extracts --mock-rules/--spy-file from its
            // argv, copies the rules it was handed to a sidecar, and appends
            // spy lines the way `oneharness mock` would.
            let dir =
                std::env::temp_dir().join(format!("skilltest-oh-mocks-{}", std::process::id()));
            std::fs::create_dir_all(&dir).unwrap();
            let rules_seen = dir.join("rules-seen.json");
            let bin = script(
                "oh-mocks",
                &format!(
                    r#"rules=""; spy=""
while [ $# -gt 0 ]; do
  [ "$1" = "--mock-rules" ] && rules="$2"
  [ "$1" = "--spy-file" ] && spy="$2"
  shift
done
cat >/dev/null
cp "$rules" '{seen}'
printf '%s
' '{{"harness":"claude-code","event":{{"tool_name":"Bash","tool_input":{{"command":"git push"}}}},"action":"stub","rule":0}}' >> "$spy"
printf '%s
' '{{"harness":"claude-code","event":{{"tool_name":"Bash","tool_input":{{"command":"ls"}}}},"action":"allow","rule":null}}' >> "$spy"
echo '{{"results":[{{"status":"ok","text":"done"}}]}}'
"#,
                    seen = rules_seen.display(),
                ),
            );
            let rules = serde_json::json!({ "rules": [
                { "match": { "event_contains": "git push" },
                  "action": { "stub": { "output": "up-to-date", "exit_code": 0 } } }
            ]});
            let plan = MockPlan {
                rules: Some(&rules),
            };
            let turn = oh_provider(bin)
                .respond_with_mocks(
                    "claude-code",
                    "sonnet",
                    &skill_ref(),
                    &[Message::user("hi")],
                    None,
                    Some(&plan),
                )
                .unwrap();
            // The compiled rules reached oneharness verbatim.
            let seen: serde_json::Value =
                serde_json::from_str(&std::fs::read_to_string(&rules_seen).unwrap()).unwrap();
            assert_eq!(seen, rules);
            // The spy log came back as records, original inputs intact.
            let records = turn.mock_calls.expect("channel was on");
            assert_eq!(records.len(), 2);
            assert_eq!(records[0].action, "stub");
            assert_eq!(records[0].rule, Some(0));
            assert_eq!(records[0].input.as_ref().unwrap()["command"], "git push");
            assert_eq!(records[1].action, "allow");
        }

        #[test]
        fn oneharness_spy_only_plan_omits_rules_flag_and_missing_log_is_empty() {
            // A spy-only plan (no rules): no --mock-rules flag, --spy-file
            // still passed; a run whose hook never fired leaves no log, which
            // reads as zero records — the channel stays Some.
            let dir =
                std::env::temp_dir().join(format!("skilltest-oh-spyonly-{}", std::process::id()));
            std::fs::create_dir_all(&dir).unwrap();
            let argv_file = dir.join("argv.txt");
            let bin = script(
                "oh-spyonly",
                &format!(
                    "echo \"$@\" > '{}'\ncat >/dev/null\necho '{{\"results\":[{{\"status\":\"ok\",\"text\":\"ok\"}}]}}'\n",
                    argv_file.display(),
                ),
            );
            let plan = MockPlan { rules: None };
            let turn = oh_provider(bin)
                .respond_with_mocks(
                    "claude-code",
                    "sonnet",
                    &skill_ref(),
                    &[Message::user("hi")],
                    None,
                    Some(&plan),
                )
                .unwrap();
            assert_eq!(turn.mock_calls, Some(Vec::new()));
            let argv = std::fs::read_to_string(&argv_file).unwrap();
            assert!(argv.contains("--spy-file"), "argv: {argv}");
            assert!(!argv.contains("--mock-rules"), "argv: {argv}");
        }

        fn api_provider_with_curl(curl: PathBuf, vendor: ApiVendor) -> ApiJudgeProvider {
            ApiJudgeProvider::new(&ApiJudgeConfig {
                vendor,
                api_key_env: Some("SKILLTEST_TEST_API_KEY".to_string()),
                base_url: Some("https://example.invalid/v1".to_string()),
                timeout_secs: 5,
                curl_bin: curl.to_string_lossy().into_owned(),
                strict_json: true,
            })
        }

        #[test]
        fn api_judge_judges_through_fake_curl() {
            // The fake curl echoes an Anthropic-shaped success body.
            let curl = script(
                "curl-ok",
                "cat >/dev/null\necho '{\"content\":[{\"type\":\"text\",\
                 \"text\":\"{\\\"value\\\": true, \\\"reason\\\": \\\"polite\\\"}\"}],\
                 \"usage\":{\"input_tokens\":9,\"output_tokens\":3}}'\n",
            );
            std::env::set_var("SKILLTEST_TEST_API_KEY", "sk-test");
            let provider = api_provider_with_curl(curl, ApiVendor::Anthropic);
            let query = JudgeQuery {
                kind: JudgeKind::Boolean,
                criterion: "polite",
                scale: None,
            };
            let verdict = provider
                .judge("claude-x", &query, &[Message::user("hi")])
                .unwrap();
            assert!(matches!(verdict.value, JudgeValue::Bool(true)));
            assert_eq!(verdict.usage.unwrap().input_tokens, Some(9));
            std::env::remove_var("SKILLTEST_TEST_API_KEY");
        }

        #[test]
        fn api_judge_simulates_user_through_fake_curl() {
            let curl = script(
                "curl-user",
                "cat >/dev/null\necho '{\"choices\":[{\"message\":\
                 {\"content\":\"sure, go on\"}}]}'\n",
            );
            std::env::set_var("SKILLTEST_TEST_API_KEY", "sk-test");
            let provider = api_provider_with_curl(curl, ApiVendor::Openai);
            let user = provider.simulate_user("gpt-x", "a patient", &[]).unwrap();
            assert_eq!(user.message, "sure, go on");
            std::env::remove_var("SKILLTEST_TEST_API_KEY");
        }

        #[test]
        fn api_judge_errors_when_key_absent() {
            let curl = script("curl-unused", "cat >/dev/null\necho '{}'\n");
            std::env::remove_var("SKILLTEST_TEST_API_KEY");
            let provider = api_provider_with_curl(curl, ApiVendor::Anthropic);
            let err = provider
                .judge(
                    "m",
                    &JudgeQuery {
                        kind: JudgeKind::Boolean,
                        criterion: "x",
                        scale: None,
                    },
                    &[],
                )
                .unwrap_err();
            assert!(matches!(
                err,
                Error::Provider {
                    kind: Some(ProviderErrorKind::Auth),
                    ..
                }
            ));
        }

        #[test]
        fn api_judge_surfaces_curl_failure() {
            let curl = script(
                "curl-fail",
                "cat >/dev/null\necho 'curl: (6) bad host' 1>&2\nexit 6\n",
            );
            std::env::set_var("SKILLTEST_TEST_API_KEY", "sk-test");
            let provider = api_provider_with_curl(curl, ApiVendor::Anthropic);
            let err = provider
                .judge(
                    "m",
                    &JudgeQuery {
                        kind: JudgeKind::Boolean,
                        criterion: "x",
                        scale: None,
                    },
                    &[],
                )
                .unwrap_err();
            assert!(err.to_string().contains("curl failed"));
            std::env::remove_var("SKILLTEST_TEST_API_KEY");
        }

        #[test]
        fn write_curl_config_sets_private_mode_and_headers() {
            let dir = std::env::temp_dir().join(format!("skilltest-cfg-{}", std::process::id()));
            std::fs::create_dir_all(&dir).unwrap();
            let path = dir.join("c.cfg");
            write_curl_config(
                &path,
                "https://api.example/v1",
                &[("x-api-key".to_string(), "secret\"quote".to_string())],
                42,
            )
            .unwrap();
            let text = std::fs::read_to_string(&path).unwrap();
            assert!(text.contains("url = \"https://api.example/v1\""));
            assert!(text.contains("max-time = 42"));
            // The quote in the header value is escaped.
            assert!(text.contains("secret\\\"quote"), "escaped header: {text}");
            let mode = std::fs::metadata(&path).unwrap().permissions().mode();
            assert_eq!(mode & 0o777, 0o600, "config is private");
        }

        #[test]
        fn api_judge_retries_a_transient_error_then_succeeds() {
            // The fake curl returns an overloaded error on its first invocation
            // and a success on the second, so the retry path in `chat` is taken.
            let dir = std::env::temp_dir().join(format!("skilltest-retry-{}", std::process::id()));
            std::fs::create_dir_all(&dir).unwrap();
            let counter = dir.join("n");
            let curl = script(
                "curl-retry",
                &format!(
                    "cat >/dev/null\nif [ -f '{c}' ]; then \
                       echo '{{\"content\":[{{\"type\":\"text\",\"text\":\"{{\\\"value\\\": true, \\\"reason\\\": \\\"ok\\\"}}\"}}]}}'; \
                     else touch '{c}'; \
                       echo '{{\"error\":{{\"type\":\"overloaded_error\",\"message\":\"busy\"}}}}'; \
                     fi\n",
                    c = counter.display(),
                ),
            );
            std::env::set_var("SKILLTEST_TEST_API_KEY", "sk-test");
            let provider = api_provider_with_curl(curl, ApiVendor::Anthropic);
            let verdict = provider
                .judge(
                    "m",
                    &JudgeQuery {
                        kind: JudgeKind::Boolean,
                        criterion: "x",
                        scale: None,
                    },
                    &[],
                )
                .unwrap();
            assert!(matches!(verdict.value, JudgeValue::Bool(true)));
            std::env::remove_var("SKILLTEST_TEST_API_KEY");
        }

        #[test]
        fn api_judge_gives_up_after_max_retries() {
            // Always overloaded: the loop exhausts MAX_RETRIES and surfaces it.
            let curl = script(
                "curl-busy",
                "cat >/dev/null\necho '{\"error\":{\"type\":\"overloaded_error\",\"message\":\"busy\"}}'\n",
            );
            std::env::set_var("SKILLTEST_TEST_API_KEY", "sk-test");
            let provider = api_provider_with_curl(curl, ApiVendor::Anthropic);
            let err = provider
                .judge(
                    "m",
                    &JudgeQuery {
                        kind: JudgeKind::Boolean,
                        criterion: "x",
                        scale: None,
                    },
                    &[],
                )
                .unwrap_err();
            assert!(matches!(
                err,
                Error::Provider {
                    kind: Some(ProviderErrorKind::Overloaded),
                    ..
                }
            ));
            std::env::remove_var("SKILLTEST_TEST_API_KEY");
        }

        #[test]
        fn api_judge_classifies_curl_timeout() {
            // curl exit 28 is a `--max-time` timeout; skilltest classifies it so
            // a slow judge surfaces as a Timeout kind, not an opaque curl failure.
            let curl = script(
                "curl-timeout",
                "cat >/dev/null\necho 'curl: (28) Operation timed out' 1>&2\nexit 28\n",
            );
            std::env::set_var("SKILLTEST_TEST_API_KEY", "sk-test");
            let provider = api_provider_with_curl(curl, ApiVendor::Anthropic);
            let err = provider
                .judge(
                    "m",
                    &JudgeQuery {
                        kind: JudgeKind::Boolean,
                        criterion: "x",
                        scale: None,
                    },
                    &[],
                )
                .unwrap_err();
            assert!(matches!(
                err,
                Error::Provider {
                    kind: Some(ProviderErrorKind::Timeout),
                    ..
                }
            ));
            std::env::remove_var("SKILLTEST_TEST_API_KEY");
        }

        #[test]
        fn api_judge_reports_missing_curl_binary() {
            std::env::set_var("SKILLTEST_TEST_API_KEY", "sk-test");
            let provider =
                api_provider_with_curl(PathBuf::from("/no/such/curl-binary"), ApiVendor::Anthropic);
            let err = provider
                .judge(
                    "m",
                    &JudgeQuery {
                        kind: JudgeKind::Boolean,
                        criterion: "x",
                        scale: None,
                    },
                    &[],
                )
                .unwrap_err();
            assert!(err.to_string().contains("could not run"));
            std::env::remove_var("SKILLTEST_TEST_API_KEY");
        }

        #[test]
        fn api_judge_surfaces_unparseable_response() {
            let curl = script("curl-garbage", "cat >/dev/null\necho 'not json at all'\n");
            std::env::set_var("SKILLTEST_TEST_API_KEY", "sk-test");
            let provider = api_provider_with_curl(curl, ApiVendor::Openai);
            let err = provider
                .judge(
                    "m",
                    &JudgeQuery {
                        kind: JudgeKind::Boolean,
                        criterion: "x",
                        scale: None,
                    },
                    &[],
                )
                .unwrap_err();
            assert!(err.to_string().contains("could not parse API response"));
            std::env::remove_var("SKILLTEST_TEST_API_KEY");
        }

        #[test]
        fn split_provider_routes_judge_and_user_through_the_api() {
            // A SplitProvider's judge/simulate_user must hit the API judge (the
            // fake curl), while respond goes to the stub responder.
            let curl = script(
                "split-curl",
                "cat >/dev/null\necho '{\"content\":[{\"type\":\"text\",\
                 \"text\":\"{\\\"value\\\": true, \\\"reason\\\": \\\"ok\\\"}\"}]}'\n",
            );
            std::env::set_var("SKILLTEST_TEST_API_KEY", "sk-test");
            let judge = api_provider_with_curl(curl, ApiVendor::Anthropic);
            let split = SplitProvider::new(Box::new(super::StubResponder), judge);
            let verdict = split
                .judge(
                    "m",
                    &JudgeQuery {
                        kind: JudgeKind::Boolean,
                        criterion: "polite",
                        scale: None,
                    },
                    &[],
                )
                .unwrap();
            assert!(matches!(verdict.value, JudgeValue::Bool(true)));
            std::env::remove_var("SKILLTEST_TEST_API_KEY");
        }

        #[test]
        fn oneharness_numeric_judge_uses_numeric_prompt() {
            // A numeric judge exercises the numeric branch of build_judge_prompt
            // (the scale text) and the numeric verdict parse path.
            let dir = std::env::temp_dir().join(format!("skilltest-ohnum-{}", std::process::id()));
            std::fs::create_dir_all(&dir).unwrap();
            let prompt_file = dir.join("prompt.txt");
            let bin = script(
                "oh-numeric",
                &format!(
                    "cat > '{}'\necho '{{\"results\":[{{\"status\":\"ok\",\"text\":\"{{\\\"value\\\": 8.5, \\\"reason\\\": \\\"warm\\\"}}\"}}]}}'\n",
                    prompt_file.display(),
                ),
            );
            let query = JudgeQuery {
                kind: JudgeKind::Numeric,
                criterion: "warmth",
                scale: Some((0.0, 10.0)),
            };
            let verdict = oh_provider(bin)
                .judge("m", &query, &[Message::assistant("hi")])
                .unwrap();
            assert!(matches!(verdict.value, JudgeValue::Number(v) if (v - 8.5).abs() < 1e-9));
            let prompt = std::fs::read_to_string(&prompt_file).unwrap();
            assert!(
                prompt.contains("scale from 0 to 10"),
                "numeric prompt: {prompt}"
            );
        }

        /// A two-turn conversation whose skill turns record tool events, run
        /// through the real [`crate::runner::Runner`] against doubled model
        /// boundaries: a fake `oneharness` that answers skill (`--system`),
        /// simulated-user and judge (`--schema`) runs from canned replies in
        /// `dir`, and records every prompt it was sent as `<role>-prompt-<n>.txt`.
        struct ToolConversation {
            dir: PathBuf,
            oneharness: PathBuf,
        }

        /// The first skill turn's second event: a `tool_result` whose output is
        /// 1,808 characters over the judge limit and which names no tool.
        fn long_output() -> String {
            format!("{}{}", "a".repeat(8_192), "b".repeat(1_808))
        }

        impl ToolConversation {
            fn new(tag: &str) -> Self {
                let dir = std::env::temp_dir().join(format!(
                    "skilltest-judge-tools-{}-{tag}",
                    std::process::id()
                ));
                let _ = std::fs::remove_dir_all(&dir);
                std::fs::create_dir_all(dir.join("skill")).unwrap();
                std::fs::write(
                    dir.join("skill/SKILL.md"),
                    "---\nname: tidier\ndescription: tidies a repo\n---\nTidy the repo.\n",
                )
                .unwrap();
                let reply = |text: &str, events: serde_json::Value| {
                    serde_json::json!({ "results": [
                        { "status": "ok", "text": text, "events": events }
                    ]})
                    .to_string()
                };
                let write = |name: &str, body: String| {
                    std::fs::write(dir.join(name), body).unwrap();
                };
                write(
                    "respond-reply-0.json",
                    reply(
                        "I checked the log and the config.",
                        serde_json::json!([
                            { "kind": "tool_call", "name": "bash",
                              "input": { "command": "cat big.log" }, "index": 0 },
                            { "kind": "tool_result", "output": long_output(), "index": 1 },
                            { "kind": "tool_call", "name": "read_file", "index": 2 },
                        ]),
                    ),
                );
                write(
                    "respond-reply-1.json",
                    reply(
                        "Pushed.",
                        serde_json::json!([
                            { "kind": "tool_call", "name": "bash",
                              "input": { "command": "git push" }, "index": 0 },
                            { "kind": "tool_result", "name": "bash",
                              "output": "Everything up-to-date", "index": 1 },
                        ]),
                    ),
                );
                write(
                    "user-reply-0.json",
                    reply("Now push it.", serde_json::Value::Null),
                );
                write(
                    "judge-reply-0.json",
                    serde_json::json!({ "results": [{ "status": "ok",
                        "text": "{\"value\": true, \"reason\": \"pushed\"}" }]})
                    .to_string(),
                );
                let oneharness = script(
                    "oh-tools",
                    &format!(
                        "d='{}'\n\
                         case \" $* \" in\n\
                         *' --schema '*) role=judge ;;\n\
                         *' --system '*) role=respond ;;\n\
                         *) role=user ;;\n\
                         esac\n\
                         n=$(ls \"$d\" | grep -c \"^$role-prompt-\")\n\
                         cat > \"$d/$role-prompt-$n.txt\"\n\
                         cat \"$d/$role-reply-$n.json\"\n",
                        dir.display()
                    ),
                );
                Self { dir, oneharness }
            }

            fn case(&self) -> crate::testcase::TestCase {
                crate::testcase::TestCase {
                    name: "pushes".into(),
                    skill: self.dir.join("skill"),
                    input: "Tidy the repo".into(),
                    workspace: None,
                    workspace_in_place: false,
                    user: Some(crate::testcase::SimulatedUser {
                        persona: "a busy maintainer".into(),
                        done_when: None,
                        max_turns: Some(2),
                    }),
                    mocks: Vec::new(),
                    spy: false,
                    evals: vec![crate::eval::Eval::Boolean(crate::eval::BooleanEval {
                        criterion: "the push reported the branch up to date".into(),
                        expected: true,
                        name: None,
                    })],
                }
            }

            fn run(&self, provider: &dyn Provider) -> crate::report::CaseRun {
                let config = crate::config::Config::default();
                let mut runs = crate::runner::Runner::new(provider, &config)
                    .run_case(&self.case())
                    .unwrap();
                assert_eq!(runs.len(), 1);
                let run = runs.remove(0);
                assert!(run.passed, "{run:?}");
                assert_eq!(run.turns, 2);
                run
            }

            fn prompt(&self, role: &str, n: usize) -> String {
                std::fs::read_to_string(self.dir.join(format!("{role}-prompt-{n}.txt")))
                    .unwrap()
                    .trim_end_matches('\n')
                    .to_string()
            }
        }

        /// What every judge backend must be sent for [`ToolConversation`]: each
        /// event in turn order with its kind, name, input and output, the long
        /// output cut to 8,192 characters with the omitted count, and the
        /// fields the recording lacks marked unavailable.
        fn expected_judge_transcript() -> String {
            format!(
                "User: Tidy the repo\n\
                 [Assistant tool activity: 3 recorded event(s), in order, as the harness recorded them]\n\
                 --- tool event 1 ---\n\
                 kind: tool_call\n\
                 name: bash\n\
                 input: {{\"command\":\"cat big.log\"}}\n\
                 output: (unavailable: not recorded)\n\
                 --- tool event 2 ---\n\
                 kind: tool_result\n\
                 name: (unavailable: not recorded)\n\
                 input: (unavailable: not recorded)\n\
                 output: {kept}\n\
                 [output truncated: 1808 of 10000 characters omitted]\n\
                 --- tool event 3 ---\n\
                 kind: tool_call\n\
                 name: read_file\n\
                 input: (unavailable: not recorded)\n\
                 output: (unavailable: not recorded)\n\
                 [end of tool activity]\n\
                 Assistant: I checked the log and the config.\n\
                 User: Now push it.\n\
                 [Assistant tool activity: 2 recorded event(s), in order, as the harness recorded them]\n\
                 --- tool event 1 ---\n\
                 kind: tool_call\n\
                 name: bash\n\
                 input: {{\"command\":\"git push\"}}\n\
                 output: (unavailable: not recorded)\n\
                 --- tool event 2 ---\n\
                 kind: tool_result\n\
                 name: bash\n\
                 input: (unavailable: not recorded)\n\
                 output: Everything up-to-date\n\
                 [end of tool activity]\n\
                 Assistant: Pushed.",
                kept = "a".repeat(8_192),
            )
        }

        /// The simulated-user prompt for [`ToolConversation`]'s first exchange,
        /// pinned literally: the prose rendering, with no tool activity.
        const EXPECTED_USER_PROMPT: &str = "You are role-playing the USER in a conversation \
            with an AI assistant. Stay in character:\n\na busy maintainer\n\n\
            Conversation so far (most recent last):\n\
            User: Tidy the repo\n\
            Assistant: I checked the log and the config.\n\n\
            Write only the user's next message. Output the message text and nothing else.";

        /// The inlined second skill prompt (no session to resume), pinned
        /// literally: the prose rendering, with no tool activity.
        const EXPECTED_RESPOND_PROMPT: &str = "Conversation so far (most recent last):\n\
            User: Tidy the repo\n\
            Assistant: I checked the log and the config.\n\
            User: Now push it.\n\n\
            Write only the assistant's next reply, following your system instructions. \
            Output the reply text and nothing else.";

        fn assert_judge_prompt(prompt: &str) {
            let expected = format!(
                "Criterion: the push reported the branch up to date\n\n\
                 Transcript:\n{}\n\nDecide whether",
                expected_judge_transcript()
            );
            assert!(prompt.contains(&expected), "judge prompt:\n{prompt}");
            assert!(!prompt.contains(&"a".repeat(8_193)), "output was not cut");
        }

        #[test]
        fn oneharness_judge_receives_recorded_tool_activity() {
            let conv = ToolConversation::new("oh");
            let run = conv.run(&oh_provider_cfg(conv.oneharness.clone(), false));
            assert_eq!(run.transcript.messages[1].events.len(), 3);
            assert_judge_prompt(&conv.prompt("judge", 0));
            assert_eq!(conv.prompt("user", 0), EXPECTED_USER_PROMPT);
            assert_eq!(conv.prompt("respond", 1), EXPECTED_RESPOND_PROMPT);
        }

        #[test]
        fn api_judge_receives_recorded_tool_activity() {
            // The skill runs through the fake oneharness; judge and simulated
            // user go to the API judge, whose fake curl records each request
            // body and answers a schema-constrained (judge) request with a
            // verdict and any other with the simulated user's reply.
            let conv = ToolConversation::new("api");
            let curl = script(
                "curl-tools",
                &format!(
                    "d='{}'\n\
                     n=$(ls \"$d\" | grep -c '^curl-body-')\n\
                     cat > \"$d/curl-body-$n.json\"\n\
                     if grep -q '\"output_config\"' \"$d/curl-body-$n.json\"; then\n\
                     echo '{{\"content\":[{{\"type\":\"text\",\"text\":\"{{\\\"value\\\": true, \\\"reason\\\": \\\"pushed\\\"}}\"}}]}}'\n\
                     else\n\
                     echo '{{\"content\":[{{\"type\":\"text\",\"text\":\"Now push it.\"}}]}}'\n\
                     fi\n",
                    conv.dir.display()
                ),
            );
            std::env::set_var("SKILLTEST_TOOLS_API_KEY", "sk-test");
            let judge = ApiJudgeProvider::new(&ApiJudgeConfig {
                vendor: ApiVendor::Anthropic,
                api_key_env: Some("SKILLTEST_TOOLS_API_KEY".to_string()),
                base_url: Some("https://example.invalid/v1".to_string()),
                timeout_secs: 5,
                curl_bin: curl.to_string_lossy().into_owned(),
                strict_json: true,
            });
            let split = SplitProvider::new(
                Box::new(oh_provider_cfg(conv.oneharness.clone(), false)),
                judge,
            );
            conv.run(&split);
            std::env::remove_var("SKILLTEST_TOOLS_API_KEY");

            let bodies: Vec<serde_json::Value> = (0..2)
                .map(|n| {
                    let raw = std::fs::read_to_string(conv.dir.join(format!("curl-body-{n}.json")))
                        .unwrap();
                    serde_json::from_str(raw.trim()).unwrap()
                })
                .collect();
            let prompt = |body: &serde_json::Value| {
                body["messages"][0]["content"].as_str().unwrap().to_string()
            };
            // Request 0 is the simulated user, request 1 the judge.
            assert!(bodies[0].get("output_config").is_none());
            assert_eq!(prompt(&bodies[0]), EXPECTED_USER_PROMPT);
            assert!(bodies[1].get("output_config").is_some());
            assert_judge_prompt(&prompt(&bodies[1]));
            assert_eq!(conv.prompt("respond", 1), EXPECTED_RESPOND_PROMPT);
        }

        #[test]
        fn supports_resume_method_matches_free_function() {
            let provider = oh_provider(PathBuf::from("/bin/true"));
            assert!(provider.supports_resume("claude-code"));
            assert!(provider.supports_resume("codex"));
            assert!(!provider.supports_resume("not-a-harness"));
        }
    }

    // Non-subprocess error-path coverage for the verdict parser and the
    // classified-error fallback.

    #[test]
    fn parse_verdict_rejects_missing_object_and_value() {
        // No JSON object at all.
        assert!(parse_verdict(JudgeKind::Boolean, "just prose, no braces").is_err());
        // A JSON object with no `value` field.
        assert!(parse_verdict(JudgeKind::Boolean, "{\"reason\": \"x\"}").is_err());
        // Malformed JSON inside the braces.
        assert!(parse_verdict(JudgeKind::Numeric, "{not: valid}").is_err());
    }

    #[test]
    fn extract_json_object_handles_reversed_braces() {
        // A stray `}` before `{` is not a valid object span.
        assert_eq!(extract_json_object("} then {"), None);
    }

    #[test]
    fn unclassified_api_error_falls_back_to_plain_provider_error() {
        // An error type we don't classify becomes an unclassified provider error.
        let raw = r#"{"error":{"type":"some_new_error","message":"odd"}}"#;
        let err = parse_chat_response(ApiVendor::Openai, raw).unwrap_err();
        assert!(matches!(err, Error::Provider { kind: None, .. }));
        assert!(err.to_string().contains("odd"));
    }

    #[test]
    fn openai_empty_choice_text_is_an_error() {
        let raw = r#"{"choices":[]}"#;
        assert!(parse_chat_response(ApiVendor::Openai, raw).is_err());
    }

    #[test]
    fn truncate_for_error_caps_length_on_a_char_boundary() {
        let long = "x".repeat(1000);
        assert_eq!(truncate_for_error(&long).chars().count(), 500);
    }
}
