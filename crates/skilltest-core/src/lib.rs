//! `skilltest-core` — the library that powers the `skilltest` CLI and, through
//! it, the language SDKs and test-framework packages.
//!
//! The flow is: load a [`Config`] and one or more [`TestCase`]s, build a
//! [`Provider`] (the boundary to `oneharness` / a model), and hand both to a
//! [`Runner`], which drives each case into a conversation, scores the transcript
//! with natural-language [`Eval`]s, and returns a [`Report`]. The report's JSON
//! form is the stable contract the language SDKs consume.
//!
//! Everything that crosses a trust boundary — config files, test-case YAML,
//! skill frontmatter, and every provider response — is parsed into a typed model
//! before use.

#![forbid(unsafe_code)]

pub mod config;
mod config_resolution;
pub mod conversation;
pub mod error;
pub mod eval;
pub mod exit;
pub mod mock;
pub mod protocol;
pub mod provider;
pub mod report;
pub mod runner;
pub mod skill;
pub mod testcase;
mod workspace;

pub use config::{
    ApiJudgeConfig, ApiVendor, CommandConfig, Config, JudgeConfig, OneharnessConfig,
    OneharnessRoleConfig, Overrides, ProviderConfig,
};
pub use conversation::{Message, Role, ToolEvent, ToolEventKind, Transcript};
pub use error::{Error, ProviderErrorKind, Result};
pub use eval::{
    BooleanEval, CallExpectation, CalledEval, Comparator, Eval, EvalDetail, EvalOutcome,
    InvokedDetail, InvokedEval, JudgeValue, NotCalledEval, NumericEval,
};
pub use exit::ExitCode;
pub use mock::{
    DenyMessage, DenySpec, FieldPredicate, FieldPredicateSpec, MockAction, MockCall, MockDecl,
    MockMatch, MockPlan, MockSet, StubOutput, StubResponse, StubSpec,
};
pub use protocol::{
    JudgeResponse, MocksPayload, ProviderRequest, ProviderResponse, RespondResponse, SkillPayload,
    UserResponse,
};
pub use provider::{
    supports_resume, ApiJudgeProvider, AssistantTurn, CommandProvider, JudgeKind, JudgeQuery,
    JudgeVerdict, OneharnessProvider, Provider, SkillDelivery, SkillRef, SplitProvider, Usage,
    UserTurn,
};
pub use report::{
    CaseRun, ErrorCode, Report, ReportError, StreamLine, Summary, ValidationFinding,
    ValidationReport,
};
pub use runner::{Runner, StreamEvent};
pub use skill::{load_skill, validate_path, validate_skill, Finding, SkillDefinition};
pub use testcase::{discover_cases, SimulatedUser, TestCase};
