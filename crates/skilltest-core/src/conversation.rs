//! The conversation model: the transcript that flows between the runner and the
//! provider, and is ultimately handed to evals.

use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// Who produced a message.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum Role {
    /// The (real or simulated) user driving the skill.
    User,
    /// The skill / assistant under test.
    Assistant,
    /// System-level framing, if a provider chooses to surface it.
    System,
}

/// What a [`ToolEvent`] records. A closed set: the two kinds of tool activity
/// are all skilltest surfaces, so a consumer can match on the value without a
/// fallback arm. oneharness also reports the agent's prose (`message`,
/// `reasoning`) and leaves its own `kind` open for future ones; none of those
/// is tool activity, and the oneharness provider drops them before they reach
/// this type.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum ToolEventKind {
    /// The skill invoked a tool.
    ToolCall,
    /// The observation the tool returned.
    ToolResult,
}

impl ToolEventKind {
    /// Every kind, in wire order.
    pub const ALL: [Self; 2] = [Self::ToolCall, Self::ToolResult];

    /// The wire string (`tool_call` / `tool_result`).
    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            Self::ToolCall => "tool_call",
            Self::ToolResult => "tool_result",
        }
    }

    /// The kind `raw` spells, or `None` when it is outside the set.
    #[must_use]
    pub fn parse(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|kind| kind.as_str() == raw)
    }
}

impl std::fmt::Display for ToolEventKind {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Refuses a value outside the set, naming the field: serde's own
/// unknown-variant error says which value was wrong but not where.
impl<'de> Deserialize<'de> for ToolEventKind {
    fn deserialize<D: serde::Deserializer<'de>>(de: D) -> Result<Self, D::Error> {
        let raw = String::deserialize(de)?;
        Self::parse(&raw).ok_or_else(|| {
            serde::de::Error::custom(format!(
                "tool event field `kind` is `{raw}`, which is not a tool event kind \
                 (expected one of: {})",
                Self::ALL.map(Self::as_str).join(", ")
            ))
        })
    }
}

/// One normalized tool-call / action event the skill took during a turn, lifted
/// from oneharness's `events` array (its `--events` output). Harness-agnostic, so
/// a consumer can inspect *what the skill did* — shell commands, file edits, tool
/// uses — across any harness, not just the final text. Mirrors the oneharness
/// action-event shape; `input` is the structured, tool-shaped args so a consumer
/// can match on the command string or file path without re-parsing.
///
/// `input` is a free-form JSON value, so `Message`/`Transcript` are `PartialEq`
/// but not `Eq`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct ToolEvent {
    /// `tool_call` (the skill invoked a tool) or `tool_result` (the observation).
    pub kind: ToolEventKind,
    /// Normalized tool name where knowable (e.g. `bash`, `edit_file`); `null` for
    /// a `tool_result` or when the harness did not name it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    /// Structured tool arguments (the command, the file path); `null` when none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub input: Option<Value>,
    /// The result/observation text, when the transcript exposed it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output: Option<String>,
    /// Position within the turn, so ordering ("did X before Y") is expressible.
    #[serde(default)]
    pub index: usize,
}

/// A single turn in the conversation.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct Message {
    pub role: Role,
    pub content: String,
    /// The normalized tool events the skill took producing this turn (assistant
    /// turns only, and only when the harness exposed a tool transcript via
    /// oneharness `--events`). Empty otherwise. Surfaced for post-hoc analysis
    /// and streamed live for short-circuiting.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub events: Vec<ToolEvent>,
}

impl Message {
    /// Build a user message.
    pub fn user(content: impl Into<String>) -> Self {
        Self {
            role: Role::User,
            content: content.into(),
            events: Vec::new(),
        }
    }

    /// Build an assistant message.
    pub fn assistant(content: impl Into<String>) -> Self {
        Self {
            role: Role::Assistant,
            content: content.into(),
            events: Vec::new(),
        }
    }

    /// Attach the turn's normalized tool events (builder style).
    #[must_use]
    pub fn with_events(mut self, events: Vec<ToolEvent>) -> Self {
        self.events = events;
        self
    }
}

/// An ordered list of messages. Thin wrapper so the type reads clearly at call
/// sites and so we can grow conversation-level helpers without churn.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct Transcript {
    pub messages: Vec<Message>,
}

impl Transcript {
    /// Start a transcript from the initial user input given to the skill.
    pub fn from_input(input: impl Into<String>) -> Self {
        Self {
            messages: vec![Message::user(input)],
        }
    }

    /// Append a message.
    pub fn push(&mut self, message: Message) {
        self.messages.push(message);
    }

    /// Number of assistant turns produced so far.
    #[must_use]
    pub fn assistant_turns(&self) -> usize {
        self.messages
            .iter()
            .filter(|m| m.role == Role::Assistant)
            .count()
    }
}
