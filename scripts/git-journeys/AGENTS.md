# scripts/git-journeys — `skilltest-scripts-git`

The tests of `scripts/` that drive a real host tool (`type:e2e`) — Git, in
throwaway repositories, and for the session hook the host's `just` — so a script
edit elsewhere in `scripts/` does not pay for them.
Their scripts and tests live in `scripts/`, which lints and formats them; a new
test that needs a real host tool joins this project's `test`, not
`skilltest-scripts`'.
