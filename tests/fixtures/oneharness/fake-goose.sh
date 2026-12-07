#!/usr/bin/env bash
# llmlint: ignore-file[new_code_lands_in_a_project] The dispatch requires a shared non-Claude paid-boundary fixture. nx.json sharedGlobals explicitly hashes tests/fixtures for the existing CLI/SDK integration projects; this script has no independent runtime or project target.
# Scripted paid Goose boundary: oneharness owns prompt schema delivery/validation.
set -euo pipefail
command -v jq >/dev/null 2>&1 || {
  echo "fake-goose: jq is unavailable; install jq and rerun the oneharness integration test" >&2
  exit 2
}
prompt=""
args=("$@")
# oneharness delivers the prompt off argv: `-i -`, the prompt on stdin.
for ((i = 0; i < ${#args[@]}; i++)); do
  if [[ "${args[$i]}" == "-i" ]]; then
    if ((i + 1 >= ${#args[@]})); then
      echo "fake-goose: -i requires an instructions file; pass -i - (stdin) and rerun the integration test" >&2
      exit 2
    fi
    if [[ "${args[$((i + 1))]}" == "-" ]]; then
      prompt="$(cat)" || {
        echo "fake-goose: could not read the instructions from stdin; check that oneharness still pipes them (-i -) and rerun the integration test" >&2
        exit 2
      }
    elif ! prompt="$(cat -- "${args[$((i + 1))]}")"; then
      echo "fake-goose: could not read instructions file ${args[$((i + 1))]}; pass -i - (stdin) and rerun the integration test" >&2
      exit 2
    fi
  fi
done
if [[ -n "${SKILLTEST_BOUNDARY_LOG:-}" ]]; then
  if ! jq -cn --arg prompt "$prompt" --arg role "${ROLE_MARKER:-goose}" \
    --arg model "${GOOSE_MODEL:-}" --arg mode "${GOOSE_MODE:-}" \
    --args '{prompt:$prompt,role:$role,model:$model,mode:$mode,argv:$ARGS.positional}' -- "${args[@]}" >>"$SKILLTEST_BOUNDARY_LOG"; then
    echo "fake-goose: could not append boundary observations; fix SKILLTEST_BOUNDARY_LOG path/permissions and rerun the integration test" >&2
    exit 2
  fi
fi
if [[ "$prompt" == *"single-line JSON object"* ]]; then
  if [[ "$prompt" == *"Score how well"* ]]; then
    printf '%s\n' '{"value":9,"reason":"goose numeric verdict"}'
  else
    printf '%s\n' '{"value":true,"reason":"goose boolean verdict"}'
  fi
else
  printf '%s\n' 'continue'
fi
