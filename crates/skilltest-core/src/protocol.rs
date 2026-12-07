//! The wire types of the [`CommandProvider`](crate::CommandProvider) JSON-lines
//! protocol — the public plug-in interface a custom provider implements
//! (`docs/protocol.md` §2).
//!
//! These types are the protocol's single source of truth: `CommandProvider`
//! serializes every request from [`ProviderRequest`] and parses every response
//! into [`RespondResponse`], [`UserResponse`] or [`JudgeResponse`], and
//! `skilltest schema provider-request` / `provider-response` emit their JSON
//! Schemas (the goldens `schemas/provider_request.schema.json` and
//! `schemas/provider_response.schema.json`, held by `just contract-check`).
//! The protocol is a cross-repository contract: change it only additively.

use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

use crate::conversation::{Message, ToolEvent};
use crate::eval::JudgeValue;
use crate::mock::MockCall;
use crate::provider::Usage;

/// The skill under test, as sent on a `respond` request.
#[derive(Debug, Serialize, JsonSchema)]
pub struct SkillPayload<'a> {
    /// The skill's name (its `SKILL.md` frontmatter `name`).
    pub name: &'a str,
    /// The skill's directory.
    pub path: &'a str,
    /// The skill's instructions (the `SKILL.md` body).
    pub instructions: &'a str,
}

/// The mock/spy block of a `respond` request. Its presence turns the channel
/// on: the provider must apply `rules` to its tool calls and answer with
/// `mock_calls`.
#[derive(Debug, Serialize, JsonSchema)]
pub struct MocksPayload<'a> {
    /// The compiled oneharness mock ruleset (`{"rules": [{"match": …,
    /// "action": …}]}`, first match wins), or `null` for a spy-only run.
    pub rules: Option<&'a serde_json::Value>,
}

/// What a `judge` request asks for, tagged by `kind`: a boolean verdict, or a
/// number on the inclusive `[min, max]` scale — the bounds come with, and only
/// with, a numeric judgement.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, JsonSchema)]
#[serde(tag = "kind", rename_all = "lowercase")]
pub enum JudgeScale {
    /// A pass/fail verdict.
    Boolean,
    /// A number on the scale.
    Numeric {
        /// The scale's lower bound.
        min: f64,
        /// The scale's upper bound.
        max: f64,
    },
}

/// One request object, written as a single line to the provider's stdin.
/// The `op` tag selects the operation; every op carries the conversation so
/// far in `messages`.
#[derive(Debug, Serialize, JsonSchema)]
#[serde(tag = "op", rename_all = "lowercase")]
pub enum ProviderRequest<'a> {
    /// Produce one assistant/skill turn.
    Respond {
        /// The harness platform under test.
        platform: &'a str,
        /// The model under test.
        model: &'a str,
        /// The skill under test.
        skill: SkillPayload<'a>,
        /// The conversation so far.
        messages: &'a [Message],
        /// A `session_id` a previous `respond` returned on this run, so a
        /// stateful provider can continue the same session.
        #[serde(skip_serializing_if = "Option::is_none")]
        session: Option<&'a str>,
        /// Present only when the run declares tool mocks or spies.
        #[serde(skip_serializing_if = "Option::is_none")]
        mocks: Option<MocksPayload<'a>>,
    },
    /// Play the simulated user for one turn.
    User {
        /// The simulated user's model.
        model: &'a str,
        /// The persona the simulated user plays.
        persona: &'a str,
        /// The conversation so far.
        messages: &'a [Message],
    },
    /// Judge the transcript against one criterion.
    Judge {
        /// The judge's model.
        model: &'a str,
        /// Whether the verdict is a boolean or a number, and the number's scale.
        #[serde(flatten)]
        scale: JudgeScale,
        /// The natural-language criterion to judge.
        criterion: &'a str,
        /// The transcript to judge.
        messages: &'a [Message],
    },
}

/// The response to a `respond` request.
#[derive(Debug, Deserialize, JsonSchema)]
pub struct RespondResponse {
    /// The assistant's reply text.
    pub message: String,
    /// The skill considers the task complete.
    #[serde(default)]
    pub done: bool,
    /// Token/cost usage for this call, each field individually optional.
    #[serde(default)]
    pub usage: Option<Usage>,
    /// A session handle the runner passes back as the next turn's `session`.
    #[serde(default)]
    pub session_id: Option<String>,
    /// Normalized tool events the provider took this turn (parallel to
    /// oneharness's `events`); absent or `null` when it surfaces none.
    #[serde(default)]
    pub events: Option<Vec<ToolEvent>>,
    /// The mock/spy records for the turn: required (may be `[]`) whenever the
    /// request carried a `mocks` block — omitting it then is a provider error —
    /// and absent otherwise.
    #[serde(default)]
    pub mock_calls: Option<Vec<MockCall>>,
}

/// The response to a `user` request.
#[derive(Debug, Deserialize, JsonSchema)]
pub struct UserResponse {
    /// The simulated user's message.
    pub message: String,
    /// The simulated user ends the conversation.
    #[serde(default)]
    pub stop: bool,
    /// Token/cost usage for this call, each field individually optional.
    #[serde(default)]
    pub usage: Option<Usage>,
}

/// The response to a `judge` request.
#[derive(Debug, Deserialize, JsonSchema)]
pub struct JudgeResponse {
    /// The verdict: a boolean for a boolean judgement, a number for a numeric
    /// one (a mismatch is a provider error).
    pub value: JudgeValue,
    /// The judge's stated reason.
    #[serde(default)]
    pub reason: String,
    /// Token/cost usage for this call, each field individually optional.
    #[serde(default)]
    pub usage: Option<Usage>,
}

/// One response object, read as the single line a provider writes to stdout.
/// Which shape applies follows from the request's `op`: `respond` →
/// [`RespondResponse`], `user` → [`UserResponse`], `judge` → [`JudgeResponse`].
/// This union exists to publish the schema; the provider parses the op's own
/// type.
#[derive(JsonSchema)]
#[serde(untagged)]
pub enum ProviderResponse {
    /// The response to `respond`.
    Respond(RespondResponse),
    /// The response to `user`.
    User(UserResponse),
    /// The response to `judge`.
    Judge(JudgeResponse),
}
