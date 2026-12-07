#!/usr/bin/env bash
# SPIKE MOCK (throwaway, never landed): recapture the two skill-selection report
# images. Runs the normal screenshot capture (which writes the `selection` scene's
# SVGs), then rasterizes them to PNG with Playwright's headless Chromium, since the
# spike report's document store takes raster images only.
#   docs/screenshots/selection-human.{svg,png}  human report, 3 selection cases
#   docs/screenshots/selection-json.{svg,png}   --format json, the failing case
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"
bash scripts/screenshots.sh
chrome="$(find "${PLAYWRIGHT_BROWSERS_PATH:-$HOME/.cache/ms-playwright}" -type f -name chrome-headless-shell 2>/dev/null | sort | tail -1)"
if [ -z "$chrome" ]; then
  echo "spike-selection-shots: no Playwright chrome-headless-shell found; run: npx playwright install chromium-headless-shell" >&2
  exit 1
fi
for name in selection-human selection-json; do
  svg="$repo_root/docs/screenshots/$name.svg"
  height="$(grep -o 'height="[0-9.]*' "$svg" | head -1 | tr -dc '0-9.')"
  "$chrome" --headless --disable-gpu --no-sandbox --hide-scrollbars \
    --screenshot="$repo_root/docs/screenshots/$name.png" \
    --window-size="835,${height%.*}" "file://$svg" >/dev/null 2>&1
done
