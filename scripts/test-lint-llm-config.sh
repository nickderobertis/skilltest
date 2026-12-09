#!/usr/bin/env bash
# Journey test for `just lint-llm-config`: drives the recipe the way a
# contributor and CI do, over these trees —
#   - a config naming a plugin URL that does not resolve   -> refused, URL named
#   - a plugin removed upstream but still in the caller's
#     llmlint cache (a plain `llmlint validate` passes)     -> refused, URL named
#   - a directive naming a rule no loaded plugin defines   -> refused, rule named
#   - llmlint absent from PATH                              -> refused, fix named
#   - this repository's own configuration                   -> passes
# Needs llmlint, python3 (a local plugin server) and network (the real plugins
# are fetched), so it stays out of `just check`. Quiet on success apart from one
# summary line.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  echo "test-lint-llm-config: cannot resolve the repository root from ${BASH_SOURCE[0]}; run it from a complete checkout" >&2
  exit 1
}
just_bin="$(command -v just)" || {
  echo "test-lint-llm-config: just not found on PATH; install it (https://just.systems) and re-run" >&2
  exit 127
}
work="$(mktemp -d)" || {
  echo "test-lint-llm-config: could not create a scratch directory; check that \$TMPDIR (or /tmp) is writable and has space, then re-run \`just test-lint-llm-config\`" >&2
  exit 1
}
server_pid=""
cleanup() {
  # Already gone is fine: the server may have exited on its own.
  [ -z "$server_pid" ] || kill "$server_pid" 2>/dev/null || true
  rm -rf "$work" || echo "test-lint-llm-config: could not remove $work; delete it by hand" >&2
}
trap cleanup EXIT

plugins="https://raw.githubusercontent.com/nickderobertis/dero-skills/main/skills/bootstrap/create-repo/assets/llmlint"
fix_hint="fix scripts/lint-llm-config.sh (or the lint-llm-config recipe), then re-run \`just test-lint-llm-config\`"

fail() {
  printf 'test-lint-llm-config: FAIL: %s\n  next: %s\n' "$1" "$2" >&2
  if [ -f "$work/out" ]; then
    sed 's/^/  | /' "$work/out" >&2 || echo "  (unreadable: $work/out)" >&2
  fi
  exit 1
}

setup_failed() { # <what could not be built>
  fail "could not build the fixture ($1) under $work" "check that it is writable and has free space, then re-run \`just test-lint-llm-config\`"
}

# Run the recipe over DIR; leave its combined output in $work/out, echo the exit code.
run_recipe() {
  local status=0
  "$just_bin" --justfile "$root/justfile" lint-llm-config --cwd "$1" >"$work/out" 2>&1 || status=$?
  echo "$status"
}

expect_refusal() { # <status> <needle> <what>
  [ "$1" -ne 0 ] || fail "$3 passed validation" "$fix_hint"
  grep -qF "$2" "$work/out" || fail "$3 refused without naming \`$2\`" "$fix_hint"
}

missing_url="$plugins/does-not-exist.llmlint.yml"
mkdir "$work/missing-plugin" || setup_failed "the missing-plugin tree"
printf 'plugins:\n  - "%s@1"\n' "$missing_url" >"$work/missing-plugin/llmlint.yml" || setup_failed "the missing-plugin config"
expect_refusal "$(run_recipe "$work/missing-plugin")" "$missing_url" "an unresolvable plugin URL"

mkdir -p "$work/www" "$work/stale-plugin" "$work/user-cache" || setup_failed "the stale-plugin trees"
printf 'version: 1\n' >"$work/www/plugin.yml" || setup_failed "the local plugin"
port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')" ||
  fail "could not pick a free local port" "check that python3 is on PATH and loopback sockets are allowed"
python3 -m http.server "$port" --bind 127.0.0.1 --directory "$work/www" >/dev/null 2>&1 &
server_pid=$!
stale_url="http://127.0.0.1:$port/plugin.yml"
served=""
for ((attempt = 0; attempt < 50; attempt++)); do
  if curl -sf -o /dev/null "$stale_url"; then
    served=1
    break
  fi
  sleep 0.1
done
[ -n "$served" ] || fail "the local plugin server never answered at $stale_url" "check that python3 and curl are on PATH and loopback sockets are allowed"
printf 'plugins:\n  - "%s@1"\n' "$stale_url" >"$work/stale-plugin/llmlint.yml" || setup_failed "the stale-plugin config"
LLMLINT_CACHE_DIR="$work/user-cache" llmlint validate --cwd "$work/stale-plugin" >"$work/out" 2>&1 ||
  fail "could not warm a cache from the local plugin server" "check python3 and llmlint are on PATH"
rm "$work/www/plugin.yml" || setup_failed "removing the local plugin"
LLMLINT_CACHE_DIR="$work/user-cache" llmlint validate --cwd "$work/stale-plugin" >"$work/out" 2>&1 ||
  fail "llmlint no longer serves a removed plugin from cache, so this case proves nothing" \
    "drop the stale-cache case from this test"
status=0
LLMLINT_CACHE_DIR="$work/user-cache" "$just_bin" --justfile "$root/justfile" lint-llm-config \
  --cwd "$work/stale-plugin" >"$work/out" 2>&1 || status=$?
expect_refusal "$status" "$stale_url" "a plugin removed upstream but still cached"

mkdir "$work/unknown-rule" || setup_failed "the unknown-rule tree"
printf 'plugins:\n  - "%s/languages/bash.llmlint.yml@1"\n' "$plugins" >"$work/unknown-rule/llmlint.yml" || setup_failed "the unknown-rule config"
# The directive is assembled at runtime so this script's own source never carries
# one (the repository-wide scan below would otherwise refuse it).
printf '#!/usr/bin/env bash\n# %s: ignore-file[no_such_rule] fixture: a rule no plugin defines\necho hi\n' 'llmlint' \
  >"$work/unknown-rule/example.sh" || setup_failed "the unknown-rule script"
expect_refusal "$(run_recipe "$work/unknown-rule")" 'unknown rule "no_such_rule"' "a directive naming an undefined rule"

status=0
HOME="$work" PATH="/usr/bin:/bin" "$just_bin" --justfile "$root/justfile" lint-llm-config \
  --cwd "$root" >"$work/out" 2>&1 || status=$?
expect_refusal "$status" "just setup-llmlint" "a run without llmlint installed"

status="$(run_recipe "$root")"
[ "$status" -eq 0 ] || fail "the repository's llmlint configuration was refused" \
  "fix the plugin URL or directive named above in llmlint.yml or the file it cites"

echo "test-lint-llm-config: ok"
