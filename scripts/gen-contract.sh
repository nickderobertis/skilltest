#!/usr/bin/env bash
# Regenerate the CLI↔SDK contract artifacts, in dependency order:
#   Rust report types -> golden JSON Schemas (schemas/)
#                     -> generated SDK models (Pydantic for Python, type
#                        declarations for TypeScript).
#
# With --check, generate into a staging dir and verify the checked-in artifacts
# match instead of writing them — this is the drift gate `just check` runs, so
# a contract change that skips regeneration (or a hand-edit of generated code)
# fails CI with the exact diff.
#
# Adding a language: generate its models from "$stage/schemas" into the staged
# mirror of its SDK directory here, and append the outputs to `artifacts`.
#
# Usage: scripts/gen-contract.sh [--check], through `just gen-contract` /
# `just contract-check`, whose targets build the CLI it reads the schemas from.
set -euo pipefail

# Refused before anything is built or written: a misspelled --check must not
# fall through to write mode and overwrite the artifacts it was asked to verify.
case "$#:${1:-}" in
  0:) mode="write" ;;
  1:--check) mode="check" ;;
  *)
    echo "gen-contract: unexpected arguments: $*; usage: scripts/gen-contract.sh [--check] (no argument regenerates, --check verifies)" >&2
    exit 2
    ;;
esac

cd "$(dirname "$0")/.." || {
  echo "gen-contract: cannot enter the repository root from $0; run it from a complete checkout" >&2
  exit 1
}

artifacts=(
  "schemas/config.schema.json"
  "sdks/python/skilltest_sdk/_config.py"
  "sdks/python/skilltest_sdk/_config_overrides.py"
  "sdks/typescript/src/generated/config.ts"
  "sdks/typescript/src/generated/config_overrides.ts"
  "schemas/report.schema.json"
  "schemas/validation.schema.json"
  "schemas/case.schema.json"
  "schemas/error.schema.json"
  "schemas/stream.schema.json"
  "schemas/provider_request.schema.json"
  "schemas/provider_response.schema.json"
  "sdks/python/skilltest_sdk/_report.py"
  "sdks/python/skilltest_sdk/_validation.py"
  "sdks/python/skilltest_sdk/_case.py"
  "sdks/python/skilltest_sdk/_error.py"
  "sdks/python/skilltest_sdk/_stream.py"
  "sdks/typescript/src/generated/report.ts"
  "sdks/typescript/src/generated/validation.ts"
  "sdks/typescript/src/generated/case.ts"
  "sdks/typescript/src/generated/error.ts"
  "sdks/typescript/src/generated/stream.ts"
)

stage="$(mktemp -d)" || {
  echo "gen-contract: could not create a staging directory; check that \$TMPDIR (or /tmp) is writable and has space, then run just gen-contract again" >&2
  exit 1
}
trap 'rm -rf "$stage" || echo "gen-contract: could not remove $stage; delete it by hand" >&2' EXIT
mkdir -p "$stage/schemas" "$stage/sdks/python/skilltest_sdk" "$stage/sdks/typescript/src/generated" || {
  echo "gen-contract: could not create the staging tree under $stage; check its permissions and free space, then run just gen-contract again" >&2
  exit 1
}

# The ruff formatter datamodel-codegen invokes discovers its config from the
# *output* path, so pin one in the staging dir to keep --check and write
# byte-identical. Must match [tool.ruff] in sdks/python/pyproject.toml.
printf 'line-length = 100\ntarget-version = "py312"\n' >"$stage/ruff.toml" || {
  echo "gen-contract: could not write $stage/ruff.toml; check the staging directory's permissions and run just gen-contract again" >&2
  exit 1
}

# The CLI is built by `skilltest-cli:build`, which the `gen-contract` and
# `contract-check` targets depend on, so the schemas come from the same build
# every other target uses.
cli="./target/debug/skilltest"
[ -x "$cli" ] || {
  echo "gen-contract: $cli is missing; run \`just gen-contract\` or \`just contract-check\`, which build it first (\`bunx nx run skilltest-cli:build\`)" >&2
  exit 1
}

# schema <kind> <file>: one golden schema from the built CLI, into the stage.
schema() {
  "$cli" schema "$1" >"$stage/schemas/$2" || {
    echo "gen-contract: could not write the $1 schema to $stage/schemas/$2; check the staging directory's permissions and run just gen-contract again" >&2
    exit 1
  }
}

schema report report.schema.json
schema validation validation.schema.json
# The input contract: the test-case shape (`--case-json` / YAML case files),
# from which each SDK's *case* models are generated — so the code-first case
# builders construct generated types and cannot drift from the Rust parse.
schema case case.schema.json
# The structured error contract: the `--format json` output when a run cannot
# produce a report, from which each SDK's error model is generated so consumers
# branch on a typed `kind` instead of parsing the message string.
schema error error.schema.json
# The streaming contract: one `--format json-stream` line (the `type`-tagged
# event/result/error envelope), from which each SDK's stream types are generated.
schema stream stream.schema.json
# The custom command-provider protocol (docs/protocol.md §2): what skilltest
# writes to a provider and what it accepts back. A plug-in interface for
# provider authors — no SDK consumes it, so it generates no models.
schema provider-request provider_request.schema.json
schema provider-response provider_response.schema.json

schema config config.schema.json
python3 schemas/config_overrides_schema.py "$stage/schemas/config.schema.json" "$stage/schemas/config_overrides.schema.json"

# Python: pydantic models via datamodel-code-generator (pinned in uv.lock).
# Run from sdks/python so the ruff formatter it invokes picks up that project's
# config and the output matches the repo's formatting.
enter_python_sdk() {
  if ! cd sdks/python; then
    echo "gen-contract: could not enter sdks/python; restore the SDK directory in this checkout and run just gen-contract again" >&2
    exit 1
  fi
}

gen_python() {
  local name="$1"
  local extra=()
  if [[ "$name" == "config" ]]; then extra=(--use-field-description --strict-nullable); fi
  (enter_python_sdk && PYTHONWARNINGS=ignore uv run --quiet datamodel-codegen \
    --input "$stage/schemas/$name.schema.json" \
    --input-file-type jsonschema \
    --output "$stage/sdks/python/skilltest_sdk/_$name.py" \
    --output-model-type pydantic_v2.BaseModel \
    --target-python-version 3.12 \
    --enum-field-as-literal all \
    --use-union-operator \
    --use-schema-description \
    --use-double-quotes \
    --disable-timestamp \
    --collapse-root-models \
    --use-title-as-name \
    --field-constraints "${extra[@]}" \
    --formatters ruff-format)
}
gen_python config
(enter_python_sdk && PYTHONWARNINGS=ignore uv run --quiet datamodel-codegen \
  --input "$stage/schemas/config_overrides.schema.json" --input-file-type jsonschema \
  --output "$stage/sdks/python/skilltest_sdk/_config_overrides.py" \
  --output-model-type typing.TypedDict --target-python-version 3.12 \
  --enum-field-as-literal all --use-union-operator --use-double-quotes \
  --disable-timestamp --collapse-root-models --use-title-as-name --use-field-description --formatters ruff-format)
(enter_python_sdk && uv run --quiet ruff check --select I --fix "$stage/sdks/python/skilltest_sdk/_config.py" "$stage/sdks/python/skilltest_sdk/_config_overrides.py" --quiet)
gen_python report
gen_python validation
gen_python case
gen_python error
gen_python stream
# The stream schema restates Report, ToolEvent, ReportError, …; import those
# from the modules that own them so a streamed event's `event` is the public
# ToolEvent class rather than a structurally equal copy.
py_sdk="$stage/sdks/python/skilltest_sdk"
python3 schemas/share_python_models.py "$py_sdk/_stream.py" "$py_sdk/_report.py" "$py_sdk/_error.py" || {
  echo "gen-contract: sharing the report and error models into $py_sdk/_stream.py failed (see above); fix schemas/share_python_models.py or the generated models it reads and run just gen-contract again" >&2
  exit 1
}
(enter_python_sdk && uv run --quiet ruff check --select I,F401 --fix --quiet "$py_sdk/_stream.py" &&
  uv run --quiet ruff format --quiet "$py_sdk/_stream.py") || {
  echo "gen-contract: tidying the imports of, or formatting, $py_sdk/_stream.py failed (ruff's error is above); fix what it names and run just gen-contract again" >&2
  exit 1
}

# TypeScript: type declarations via json-schema-to-typescript (pinned in
# bun.lock). Types only by design — the drift gate is what guarantees
# the shape, so the SDK does not re-validate it at runtime.
ts_banner=$(
  cat <<'BANNER'
/* eslint-disable -- Generated schema declarations are checked by tsc and contract drift; hand-written lint rewrites would violate the Rust contract. */
/**
 * Generated from the golden JSON Schemas in schemas/ by `just gen-contract`.
 * DO NOT MODIFY BY HAND — change the Rust report types and regenerate; the
 * contract drift gate fails while this file is stale.
 */
BANNER
)

gen_typescript() {
  local name="$1"
  (
    cd sdks/typescript || {
      echo "gen-contract: cannot enter sdks/typescript; run just gen-contract from a complete checkout" >&2
      exit 1
    }
    bunx json2ts \
      -i "$stage/schemas/$name.schema.json" \
      -o "$stage/sdks/typescript/src/generated/$name.ts" \
      --additionalProperties false \
      --bannerComment "$ts_banner"
  ) || {
    echo "gen-contract: generating the TypeScript $name model failed (see above); run just gen-contract again once it is fixed" >&2
    exit 1
  }
}
gen_typescript config
gen_typescript config_overrides
gen_typescript report
gen_typescript validation
gen_typescript case
gen_typescript error
gen_typescript stream

status=0
for artifact in "${artifacts[@]}"; do
  if [[ "$mode" == "check" ]]; then
    if ! diff -u "$artifact" "$stage/$artifact" >/dev/null 2>&1; then
      echo "stale contract artifact: $artifact" >&2
      diff -u "$artifact" "$stage/$artifact" >&2 || true
      status=1
    fi
  else
    cp "$stage/$artifact" "$artifact" || {
      echo "gen-contract: could not write $artifact from $stage/$artifact; check that $artifact and its directory are writable, then run just gen-contract again (artifacts listed before it are already regenerated)" >&2
      exit 1
    }
  fi
done

if [[ "$status" -ne 0 ]]; then
  echo "contract artifacts are out of date with the Rust report types — run \`just gen-contract\` and commit the result" >&2
  exit "$status"
fi
