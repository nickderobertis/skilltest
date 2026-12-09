# tests/ — fixture conventions

`tests/fixtures/` holds the sample skills and test cases the e2e suites share
across all three stacks (Rust, pytest, vitest). Keep them small, deterministic,
and authored for the `skilltest-fake-provider`.

## Layout

- `fixtures/skills/<name>/SKILL.md` — a sample skill. The greeter is the happy
  path; `invalid/` deliberately omits a `description` to exercise validation;
  `deployer/` scripts three shell calls (`git push origin main`, `git status`,
  `rm -rf /tmp/build`) for the mock/spy suites to intercept and observe;
  `poller/` checks `jobctl status build-42` twice per turn for the stub-sequence
  journeys.
- `fixtures/sequence/` — the stub-sequence case, kept out of `cases/` (whose
  directory run counts its cases) and shared by the fake-provider e2e and the
  hermetic oneharness tier.
- `fixtures/cases/*.yaml` — sample test cases. Each names the journey it covers
  (`greet_pass`, `greet_fail`, `greet_numeric`, `booking_multiturn`).
- `fixtures/oneharness/` — the hermetic tier: the `fake-claude.sh` shim (a
  scripted claude CLI that executes the installed mock hook) + its `cases/`,
  and `fake-codex.sh`, a scripted codex following the live `toolrunner` skill
  (`FAKE_CODEX_SCENARIO` picks its behavior) that the codex mock-phase tests
  run `scripts/e2e-lib.sh`'s live mock phase over. `results/<status>.json` are
  run reports the real `oneharness` wrote, one per status it reports, with the
  scratch path replaced by `/recorded`; re-record one by running `oneharness
  run --harness claude-code --no-config --no-history --format json` against a
  stand-in harness binary that produces that status.
  `mock-harness-run.sh` stands where `--oneharness-bin` points for the
  selection tests: it records skilltest's argv, then runs the real oneharness
  with `--mock-harness claude-code` and a scripted transcript.
  `sealed-claude.sh` and `sealed/` are the sealed-domain journey's
  (`crates/skilltest-oneharness-e2e/tests/sealed_domain.rs`): a scripted Claude Code
  that answers a sealed run's `initialize` handshake, plays subject or judge
  with `SUBJECT-MARKER`/`JUDGE-MARKER` replies, and for a `VIOLATE` prompt
  records a write outside the allowed path when sealed and inside it when
  unsealed, plus the two cases it runs.
- `fixtures/selection/` — skill-selection cases: `workspace/` (an `AGENTS.md`
  and two installed skills; its `fake-select:` lines script which skills the
  fake provider reports per prompt), `cases/` (three prompts that select
  `scheduler`, the folder the plugins parametrize over), `misses/` (another
  skill, no skill), `unreported.yaml` (no report at all) and `in_force.yaml`
  (`invoked` without `workspace`, refused).
- `fixtures/smoke/` — a self-contained case (`greet.skilltest.yaml`) **and its own
  skill copy**, used by the bundle smoke (`scripts/smoke-{python,npm}-bundle.sh`).
  Kept standalone — no shared skill, no `conftest` above it — so it can be copied into
  a fresh consumer project that has only the published packages installed.

## Authoring fixtures for the fake provider

The fake provider is deterministic, so fixtures encode the expected behaviour
directly:

- A skill's reply comes from a `fake-reply:` marker in its `SKILL.md` body
  (usually inside an HTML comment). Put the substrings the evals check into that
  reply.
- Each `fake-tool: <name> <command>` marker is one scripted tool call. Under
  `mocks:`, a stub/deny surfaces its output/message into the reply as
  `[<tool>] <text>`, so an eval can assert the canned result reached the model.
- A boolean/numeric `criterion` requires every **backtick-quoted** substring to
  appear in the assistant text. A `turns>=N` token (un-quoted) is true once the
  conversation has N assistant turns — use it for multi-turn `done_when`.
- A simulated user's reply comes from a `say:` marker in its `persona`.
- In a selection workspace's `AGENTS.md`, each `fake-write: <relative path> <text>`
  marker writes that file under the folder the agent runs in, standing in for
  an agent editing its project.

## Keep the failure path real

Every suite must keep at least one fixture that *fails* (`greet_fail.yaml`) and
the malformed/missing-provider paths, so the e2e proves skilltest reports
failures and exits non-zero — not just that the happy path works.

## Live fixtures and the `#[ignore]` exceptions

`tests/fixtures/live/` holds fixtures for the live suite — a `pong` skill that
always replies "pong" and an `echo-ok` two-turn skill — kept *separate* from
`fixtures/cases/` so the deterministic directory-run test still sees exactly the
fake-provider cases. They are near-deterministic on purpose so a real judge has an
unambiguous verdict. `live/selection/` is the live selection case: a workspace
whose two skills have descriptions that do not overlap, so one prompt has one
right pick (`CLAUDE.md` there links to `AGENTS.md`, the file Claude Code reads).

Only two kinds of suite may be `#[ignore]` (never to speed up the gate — split
genuinely slow journeys into a target CI still runs instead): the live projects'
suites under `live/` (`live/claude/tests/live.rs`, `just test-live`;
`live/judge-api/tests/live_api_judge.rs`, `just test-judge-api` — real harness,
model or API), and `crates/skilltest-oneharness-e2e/tests/oneharness_integration.rs`
(deterministic and credential-free, but it needs the `oneharness` binary on
PATH — the `fake-claude.sh` shim executes the installed mock hook; `just
test-oneharness`).

When the JSON contract changes, run `just gen-contract` (the SDK models are
generated from the Rust types) and update the fixtures to match.
