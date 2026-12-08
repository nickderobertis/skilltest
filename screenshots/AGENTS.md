# Terminal screenshots

Deterministic SVG screenshots of skilltest's **real** CLI output, gated by
[screencomp](https://github.com/nickderobertis/screencomp). Informational —
**never part of `just check`**; the visual-docs steps of `ci.yml`'s `lint` job
own the comparison on PRs.

## What it is

`scripts/screenshots.sh` drives the **real release `skilltest` binary** against
the bundled deterministic `skilltest-fake-provider` (the `fake-provider` feature)
and the dedicated fixtures in `fixture/` — exactly as the e2e suite drives the
built CLI — so the captured text is genuine CLI output; only the model is faked
(no harness, no network, no cost). Each scene is rendered to an SVG by
[`freeze`](https://github.com/charmbracelet/freeze).

One shot per command (`run`, with a `format` toggle between the human and JSON
reports, then `mocks`, `validate` and `init`), so the gallery documents the whole
CLI surface. Every scene shows a real outcome, never a vacuous pass: the `run`
fixture holds a failing case, the `mocks` skill really attempts the denied call,
and one `validate` skill is broken. The script therefore expects each scene's
exit status and refuses any other.

skilltest's human output is **plain text** (no ANSI colour, no `--color` flag),
so every scene renders the same way (`freeze --language ansi` on plain text). The
window styling (`freeze`'s theme) is what tints the rendered text; that is fixed
and deterministic.

**Consistent text size.** Every scene is rendered at a fixed window width
(`freeze --width 835`, with `--wrap 92` folding the few over-wide lines — the
itemized mock violation's observed-calls trail), so the gallery/README — which
display each SVG at one fixed width — render the text at the same size on every
card. Without this, auto-width made a narrow `init` scale up huge and a wide
`json` shrink.

**Path stability** (so the bytes/hashes are identical on every machine): the
`run` and `mocks` scenes are captured from within `fixture/`, so the cases'
relative `skill:` paths (and the `json` scene's `skill` field) stay relative
(`cases/../skills/scheduler`), never a per-checkout absolute path. `validate` is
captured from `fixture/` too, so the finding's skill path is the stable
`skills/broken`. The fake provider emits no timestamps, usage, or session ids, so
there is nothing else volatile to normalize.

## Why it is byte-reproducible (and needs no container)

screencomp gates on the **hash** of each image, so capture must be deterministic.
Unlike a rasterized PNG (whose anti-aliasing drifts across CPUs), an SVG is pure
layout math. We pin both inputs:

- **`freeze` is version-pinned** (`just`'s `freeze-version`, the CI
  `capture-command`, and `screenshots-tools` all agree on `0.2.2`).
- **The font is vendored** (`fonts/JetBrainsMono-Regular.ttf`, OFL — see
  `fonts/JetBrainsMono-OFL.txt`) and passed via `--font.file`, so freeze never
  fetches one over the network (which also makes capture offline and fast). The
  font is embedded into each SVG as base64, so the file renders the same on
  GitHub and crates.io with nothing external to load.

The result: identical bytes on every machine and runner, so a single `x64`
lane and baseline cover everyone — the SVG only changes when the output's
**content or formatting** changes, which is exactly what the gate should catch.

## Outputs

- `shots/current/<arch>/captures.json` + the SVGs — the capture screencomp reads
  (gitignored; regenerated). `$SHOTS_OUT` overrides the directory.
- `shots/baseline/<arch>.json` — the committed digest baseline (no images).
- `docs/screenshots/*.svg` — the committed copies embedded in the README.

## The animated demo GIF (`docs/screenshots/demo.gif`)

The SVGs are static; the README **hero** is an animated GIF of a typical run end
to end — each case resolving from queued to passed/failed as its evals return,
then clearing to reveal the genuine report. `scripts/demo-gif.py` drives the
**real release binary** against the same `fixture/cases/` for its data (genuine
cases, evals, and report), then reconstructs the frames and renders them with the
same **vendored JetBrains Mono font** — Pillow only, no `ttyd`/`ffmpeg`. Unlike
the SVGs it is **not** hash-gated (a GIF isn't byte-reproducible across Pillow
versions), so it is regenerated on demand (`just screenshots-gif`) and committed.
Regenerate it when the run/report format changes (`crates/skilltest-core/src/report.rs`).

## The strict gate

CI (`fail-on-drift: true`) fails when a capture diverges from the canonical
gallery; ordinary Git pushes capture nothing. screencomp is installed
separately from `just screenshots-tools` (see its README); CI installs both.

## Changing the screenshots

Editing the report format (`crates/skilltest-core/src/report.rs`), the eval
detail summaries (`eval.rs`), the CLI surface (`cli.rs`), the scaffold text
(`scaffold.rs`), the fake provider (`fake_provider.rs`), the fixtures, or the
scenes in `scripts/screenshots.sh` will change the SVGs. That is expected — run
`just screenshots-bless` and commit the new baseline + `docs/screenshots/`.
Bumping `freeze-version` or the vendored font reflows every shot; bless once and
keep the three `freeze` version references in sync.
