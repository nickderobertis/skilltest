# Terminal screenshots

Deterministic SVG screenshots of skilltest's **real** CLI output, gated by
[screencomp](https://github.com/nickderobertis/screencomp). Informational —
**never part of `just check`**; the visual-docs steps of `ci.yml`'s `lint` job
own the comparison on PRs.

## Constraints a scene must keep

- **Genuine output.** A scene is the release binary's own text against the
  fake provider and `fixture/`; only the model is faked. Never hand-write or
  post-edit a capture.
- **A real outcome.** Every scene shows a result, never a vacuous pass, and
  states the exit status it expects.
- **One window width.** The gallery and README show every SVG at one width, so
  a scene at another width renders its text at another size.
- **No machine-specific bytes.** screencomp compares hashes, so a capture must
  be identical on every machine: scenes run from within `fixture/` to keep
  paths relative, and nothing volatile (timestamps, usage, session ids) may
  reach the output. That is why one `x64` baseline covers every runner.
- **Pinned renderer, vendored font.** A different `freeze` version or font
  reflows every shot. The version is stated in three places that must agree
  (`just`'s `freeze-version`, the CI `capture-command`, `screenshots-tools`);
  the font is `fonts/JetBrainsMono-Regular.ttf` (OFL, licence beside it),
  never fetched.

## Outputs

Only the digest baseline (`shots/baseline/<arch>.json`, no images) and the
README's copies (`docs/screenshots/*.svg`) are committed; the capture itself
(`shots/current/`, or `$SHOTS_OUT`) is gitignored and regenerated.

## The animated demo GIF (`docs/screenshots/demo.gif`)

The README hero. It is **not** hash-gated — a GIF is not byte-reproducible
across Pillow versions — so it is regenerated on demand (`just
screenshots-gif`) and committed. Its data must stay the release binary's real
report over `fixture/cases/`.

## Changing the screenshots

A change to the report format, the eval detail summaries, the CLI surface, the
scaffold text, the fake provider, the fixtures or the scenes changes the SVGs.
That is expected: run `just screenshots-bless` and commit the new baseline and
`docs/screenshots/`; regenerate the GIF when the run or report format changes.
