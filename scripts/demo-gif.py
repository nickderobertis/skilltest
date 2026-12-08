#!/usr/bin/env python3
"""Render the animated demo GIF of a typical `skilltest run` (the README hero).

Like `scripts/screenshots.sh`, this drives the **real release `skilltest` binary**
against the bundled deterministic `skilltest-fake-provider` and the dedicated
fixtures under `screenshots/fixture/` — so the cases, evals, and final report are
genuine CLI output, only the model is faked (no harness, no network, no cost).
The CLI prints its report all at once, not as a live view, so instead of
capturing a PTY (which would need ttyd/ffmpeg) we reconstruct the end-to-end run
the way a viewer experiences it — each case resolving from queued to
passed/failed as its evals return, then clearing to reveal the genuine report —
from a real run's structured output, and render the frames with the **vendored,
pinned JetBrains Mono font** (`screenshots/fonts/`, the same one the SVG
screenshots use). The result is deterministic and self-contained (Pillow only).

The GIF is informational, like the screenshots — it is NOT hash-gated (a GIF is
not byte-reproducible across Pillow versions), so it is regenerated on demand with
`just screenshots-gif` and committed to `docs/screenshots/demo.gif`.
"""

from __future__ import annotations

import json
import os
import shlex
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import NamedTuple

# Pillow is this on-demand script's own requirement (`just screenshots-gif` checks
# for it), deliberately outside the workspace lock that the gate's venv installs.
from PIL import Image, ImageDraw, ImageFont  # ty: ignore[import-not-found]

type Color = tuple[int, int, int]

# GitHub-dark palette, matching the SVG screenshots' window (bg #0d1117).
BG: Color = (13, 17, 23)
BAR: Color = (22, 27, 34)
FG: Color = (201, 209, 217)
DIM: Color = (139, 148, 158)
GREEN: Color = (63, 185, 80)
RED: Color = (248, 81, 73)
YELLOW: Color = (210, 153, 34)
CYAN: Color = (57, 197, 207)
DOTS: list[Color] = [
    (255, 95, 86),
    (255, 189, 46),
    (39, 201, 63),
]  # traffic-light window dots

# A rotating quadrant-block spinner. The vendored JetBrains Mono renders these as
# four *distinct* glyphs (unlike braille or quadrant circles, which collapse to a
# single fallback glyph at this size — making the animation freeze).
SPINNER = "▖▘▝▗"
MIN_COLS = 56  # a floor so the window never looks cramped
FONT_SIZE = 20
PAD = 24
BAR_H = 40
FRAME_MS = 130  # per animation frame
HOLD_MS = 2800  # hold on the final report


# The CLI exits 1 when an eval fails, which the demo cases do on purpose; any
# other non-zero exit means the run itself broke.
REPORTING_EXITS = (0, 1)
BUILD_HINT = (
    "build both with `cargo build --release --locked --features fake-provider "
    "-p skilltest-cli --bin skilltest --bin skilltest-fake-provider`, or point "
    "SKILLTEST_BIN / SKILLTEST_FAKE_BIN at existing binaries"
)


class DemoGifError(Exception):
    """A failure whose message already names the cause and the next action."""


class Segment(NamedTuple):
    """A run of text drawn in one color."""

    text: str
    color: Color


type Line = list[Segment]


@dataclass(frozen=True)
class Frame:
    lines: list[Line]
    duration_ms: int


@dataclass(frozen=True)
class CaseResult:
    """The part of one report run the animation shows."""

    case: str
    passed: bool


@dataclass(frozen=True)
class Demo:
    """Where the binaries and fixture cases the demo drives live."""

    skilltest: str
    fake_provider: str
    fixture: str

    def run(self, extra: list[str]) -> str:
        """Drive the real binary against the fixture cases with the fake
        provider and return its stdout."""
        command = [
            self.skilltest,
            "run",
            "cases",
            "--provider",
            self.fake_provider,
            "--platform",
            "demo",
            "--model",
            "fake",
            *extra,
        ]
        try:
            result = subprocess.run(
                command,
                cwd=self.fixture,
                env=dict(os.environ),
                capture_output=True,
                text=True,
                check=False,
            )
        except OSError as err:
            raise DemoGifError(
                f"could not start {self.skilltest}: {err}; {BUILD_HINT}"
            ) from err
        if result.returncode not in REPORTING_EXITS:
            raise DemoGifError(
                f"`skilltest run` exited {result.returncode}: "
                f"{result.stderr.strip() or '(no stderr)'}; reproduce it with "
                f"`cd {shlex.quote(self.fixture)} && {shlex.join(command)}`, fix what "
                "it names, then run `just screenshots-gif` again"
            )
        return result.stdout

    def case_results(self) -> list[CaseResult]:
        """The cases of a real run, in the order the animation resolves them."""
        return parse_case_results(self.run(["--format", "json"]))

    def report_lines(self) -> list[str]:
        """The genuine plain-text final report (what the animation clears to reveal)."""
        return self.run([]).splitlines()


def parse_case_results(stdout: str) -> list[CaseResult]:
    """Validate the `--format json` report down to the two fields the animation
    reads. The generated `skilltest_sdk` Report model is not used: this script
    runs under the host `python3` with only Pillow, outside the workspace venv
    that installs the SDK."""
    malformed = (
        "rebuild the binaries so they match this checkout "
        "(`just screenshots-gif` does), then run it again"
    )
    try:
        report = json.loads(stdout)
    except json.JSONDecodeError as err:
        raise DemoGifError(
            f"`skilltest run --format json` did not print JSON ({err}); {malformed}"
        ) from err
    match report:
        case {"runs": [*runs]} if runs:
            pass
        case _:
            raise DemoGifError(
                f"the JSON report carries no non-empty `runs` list; {malformed}"
            )
    results: list[CaseResult] = []
    for run in runs:
        match run:
            case {"case": str(case), "passed": bool(passed)}:
                results.append(CaseResult(case=case, passed=passed))
            case _:
                raise DemoGifError(
                    f"a report run lacks a string `case` or a boolean `passed` "
                    f"(got {run!r}); {malformed}"
                )
    return sorted(results, key=lambda result: result.case)


def build_frames(order: list[CaseResult], human: list[str]) -> list[Frame]:
    total = len(order)

    frames: list[Frame] = []
    done: dict[str, bool] = {}
    running: str | None = None
    spin = 0

    def render(spin_i: int) -> list[Line]:
        sp = SPINNER[spin_i % len(SPINNER)]
        finished = len(done)
        lines: list[Line] = [
            [Segment(f"{sp} skilltest run cases  ({finished}/{total} cases)", CYAN)]
        ]
        lines.append([Segment("", FG)])
        for result in order:
            name = result.case
            label = f"{name} [demo/fake]"
            if name in done:
                if done[name]:
                    lines.append(
                        [
                            Segment("✓ ", GREEN),
                            Segment(label, FG),
                            Segment("  PASS", GREEN),
                        ]
                    )
                else:
                    lines.append(
                        [Segment("✗ ", RED), Segment(label, FG), Segment("  FAIL", RED)]
                    )
            elif name == running:
                lines.append(
                    [
                        Segment(f"{sp} ", CYAN),
                        Segment(label, FG),
                        Segment("  running", CYAN),
                    ]
                )
            else:
                lines.append(
                    [
                        Segment(f"{sp} ", CYAN),
                        Segment(label, DIM),
                        Segment("  queued", DIM),
                    ]
                )
        return lines

    # Opening beat: everything queued.
    for _ in range(3):
        frames.append(Frame(render(spin), FRAME_MS))
        spin += 1

    # Each case runs, then resolves to its real pass/fail.
    for result in order:
        running = result.case
        for _ in range(3):
            frames.append(Frame(render(spin), FRAME_MS))
            spin += 1
        running = None
        done[result.case] = result.passed
        frames.append(Frame(render(spin), FRAME_MS))
        spin += 1

    # Settle on the fully-resolved view briefly...
    for _ in range(3):
        frames.append(Frame(render(spin), FRAME_MS))
        spin += 1

    # ...then the view clears and the genuine report is revealed.
    frames.append(Frame([colorize_report(line) for line in human], HOLD_MS))
    return frames


def colorize_report(line: str) -> Line:
    """Colorize a plain report line the way a colorized human report would."""
    if line.startswith(("FAIL", "ERROR")):
        head, _, rest = line.partition(" ")
        return [Segment(head, RED), Segment(" " + rest, FG)]
    if line.startswith(("PASS", "OK")):
        head, _, rest = line.partition(" ")
        return [Segment(head, GREEN), Segment(" " + rest, FG)]
    if line.lstrip().startswith("-"):
        return [Segment(line, DIM)]
    return [Segment(line, FG)]


def render_gif(frames: list[Frame], font_path: str, out: str) -> None:
    font = ImageFont.truetype(font_path, FONT_SIZE)
    cw = int(font.getlength("M"))
    asc, desc = font.getmetrics()
    lh = asc + desc + 6
    rows = max(len(frame.lines) for frame in frames)
    # Size the window to the widest line any frame draws (the final report's
    # itemized failing eval), so nothing is ever clipped — with a floor.
    cols = max(
        MIN_COLS,
        max(
            sum(len(segment.text) for segment in line)
            for frame in frames
            for line in frame.lines
        ),
    )
    width = PAD * 2 + cols * cw
    height = BAR_H + PAD + rows * lh + PAD

    def draw_frame(lines: list[Line]) -> Image.Image:
        img = Image.new("RGB", (width, height), BG)
        d = ImageDraw.Draw(img)
        # Window chrome: a title bar with three traffic-light dots.
        d.rectangle([0, 0, width, BAR_H], fill=BAR)
        for i, col in enumerate(DOTS):
            cx = PAD + i * 22
            cy = BAR_H // 2
            d.ellipse([cx - 6, cy - 6, cx + 6, cy + 6], fill=col)
        y = BAR_H + PAD
        for line in lines:
            x = PAD
            for segment in line:
                d.text((x, y), segment.text, font=font, fill=segment.color)
                x += int(font.getlength(segment.text))
            y += lh
        return img

    imgs = [draw_frame(frame.lines) for frame in frames]
    try:
        Path(out).parent.mkdir(parents=True, exist_ok=True)
        imgs[0].save(
            out,
            save_all=True,
            append_images=imgs[1:],
            duration=[frame.duration_ms for frame in frames],
            loop=0,
            optimize=True,
            disposal=2,
        )
    except OSError as err:
        raise DemoGifError(
            f"could not write {out}: {err}; make its directory writable, or set "
            "DEMO_GIF_OUT to a path that is, then run `just screenshots-gif` again"
        ) from err


def main() -> int:
    root = Path(__file__).resolve().parent.parent
    demo = Demo(
        skilltest=os.environ.get(
            "SKILLTEST_BIN", str(root / "target/release/skilltest")
        ),
        fake_provider=os.environ.get(
            "SKILLTEST_FAKE_BIN", str(root / "target/release/skilltest-fake-provider")
        ),
        fixture=str(root / "screenshots/fixture"),
    )
    font_path = str(root / "screenshots/fonts/JetBrainsMono-Regular.ttf")
    out = os.environ.get("DEMO_GIF_OUT", str(root / "docs/screenshots/demo.gif"))

    prerequisites = {
        demo.skilltest: BUILD_HINT,
        demo.fake_provider: BUILD_HINT,
        font_path: "restore the vendored font with `git checkout -- screenshots/fonts`",
    }
    for path, fix in prerequisites.items():
        if not Path(path).exists():
            print(f"demo-gif: missing {path}; {fix}", file=sys.stderr)
            return 1

    try:
        frames = build_frames(demo.case_results(), demo.report_lines())
        render_gif(frames, font_path, out)
    except DemoGifError as err:
        print(f"demo-gif: {err}", file=sys.stderr)
        return 1
    print(f"demo-gif: wrote {out} ({len(frames)} frames)", file=sys.stderr)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
