#!/usr/bin/env bash
# Moves every manifest to the next release's version, before release-plz.yml
# opens the release pull request.
#
# release-plz writes the Cargo manifests and CHANGELOG.md and has no hook for
# anything else, so a pull request it opened alone would carry the Python and
# npm packages at the previous version. This runs its `update` in the checkout,
# reads the version it chose and hands it to scripts/set-version.sh; the
# `release-plz release-pr` that follows then commits the whole tree
# (release-plz.toml's `allow_dirty`).
#
# release-plz reads only the commits that touch the crates, so this also asks
# Nx: a release-worthy commit since the last release tag (release-plz.toml's
# `release_commits`) that affects a project release-targets.toml publishes
# raises the same lockstep release, a `feat` or a breaking change to a minor
# and anything else to a patch. The release takes the greater of the two
# levels. When Nx's is greater, this writes the changelog section and every
# manifest itself; if release-plz proposed a version too, its `release-pr`
# reads the crates' version from the workspace and opens the pull request at
# Nx's level, and otherwise scripts/open-release-pr.sh opens it.
#
# Usage: prepare-release-version.sh
#   RELEASE_PLZ names the release-plz binary; default `release-plz` on PATH.
#
# It records what it decided in target/release-proposal for `just release-pr`:
# `release-plz X.Y.Z` (release-plz opens its pull request), `nx X.Y.Z` (only
# Nx selected a release) or `none`. One line on success. Exit codes:
# 0 every manifest is at the proposed version, or nothing proposed one; 1 a
# step failed; 2 invalid invocation.
set -euo pipefail

fail() { # <problem> <next action> [status]
  echo "prepare-release-version: $1; $2" >&2
  exit "${3:-1}"
}

[ "$#" -eq 0 ] || fail "it takes no arguments and received $#" "run it bare, from any directory of the checkout" 2
release_plz="${RELEASE_PLZ:-release-plz}"
command -v "$release_plz" >/dev/null 2>&1 ||
  fail "release-plz ('$release_plz') is not runnable" "install the version .github/ci-tool-versions pins (just release-plz-tool), or point RELEASE_PLZ at it" 2

cd "$(dirname "$0")/.." || fail "cannot enter the repository root from $0" "run it from a complete checkout"

# The lockstep version, as [workspace.package] states it.
workspace_version() {
  local version
  version="$(sed -n 's/^version = "\([^"]*\)"$/\1/p' Cargo.toml | head -n 1)" ||
    fail "could not read Cargo.toml" "restore it from git"
  printf '%s' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' ||
    fail "Cargo.toml's [workspace.package] version is '$version', not X.Y.Z" "restore the released version there"
  printf '%s' "$version"
}

# release-plz proposes from what differs from HEAD, so an earlier bump left in
# the tree would be read as the baseline.
dirty="$(git status --porcelain --untracked-files=no)" ||
  fail "git could not read the checkout's status" "run it inside the repository's git checkout"
[ -z "$dirty" ] ||
  fail "the checkout has uncommitted changes to tracked files" "commit or restore them (git checkout -- .), then rerun"

before="$(workspace_version)"
tag="v$before"

# The run that merges a release pull request cuts its tag first, through the
# forge's API (`release-plz release`), so the tag is on origin but not in this
# clone, which was checked out before it existed.
if ! git rev-parse --quiet --verify "refs/tags/$tag" >/dev/null; then
  fetched="$(git fetch --quiet --no-tags origin "refs/tags/$tag:refs/tags/$tag" 2>&1)" || {
    printf '%s\n' "$fetched" >&2
    fail "the last release's tag $tag is not in this clone, and origin did not serve it (git's reason above)" "fetch it (git fetch --tags), or cut the $tag release if it never was"
  }
fi

# The release-plz.toml this run and the `release-plz release-pr` after it read.
# `git_only` looks each package up in the workspace at the last `v*` tag and
# fails on one that tag lacks, so a crate new since that tag reads its own tag
# name instead: none exists, and release-plz releases it as new, like any other.
config=target/release-plz.toml
mkdir -p target || fail "could not create target/" "check the checkout's permissions"
python3 - "$tag" "$config" <<'PY' || fail "could not write $config from release-plz.toml (reason above)" "fix what it names, then rerun"
import re, subprocess, sys, tomllib

tag, out = sys.argv[1:]
text = open("release-plz.toml").read()
try:
    config = tomllib.loads(text)
except tomllib.TOMLDecodeError as error:
    sys.exit(f"release-plz.toml is not valid TOML: {error}")
listed = subprocess.run(["git", "ls-tree", "-r", "--name-only", tag], capture_output=True, text=True)
if listed.returncode != 0:
    sys.exit(f"the last release's tag {tag} is not in this clone; fetch it (git fetch --tags)")
names_at_tag = set()
for path in listed.stdout.splitlines():
    if path == "Cargo.toml" or path.endswith("/Cargo.toml"):
        shown = subprocess.run(["git", "show", f"{tag}:{path}"], check=True, capture_output=True, text=True)
        table = tomllib.loads(shown.stdout).get("package")
        # A virtual workspace root has no [package]; any other shape names no crate either.
        if isinstance(table, dict) and isinstance(table.get("name"), str):
            names_at_tag.add(table["name"])
packages = config.get("package", [])
if not isinstance(packages, list):
    sys.exit("release-plz.toml's `package` is not a list of [[package]] tables")
for package in packages:
    if not (
        isinstance(package, dict)
        and isinstance(package.get("name"), str)
        and isinstance(package.get("git_only", False), bool)
        and isinstance(package.get("git_tag_name", ""), str)
    ):
        sys.exit(f"release-plz.toml has a [[package]] {package!r}: it needs a string name, git_only, if set, true or false, and git_tag_name, if set, a string")
# A [[package]] header inside a multi-line string is all that could make these differ; none
# is written here, and a test of it would hold only a contrived file, so it is refused untested.
headers = list(re.finditer(r"^\[\[package\]\][ \t]*(?:#.*)?\n", text, re.M))
if len(headers) != len(packages):
    sys.exit(f"release-plz.toml has {len(headers)} [[package]] header lines for {len(packages)} packages")
# From the last, so each insertion leaves the earlier headers where they were found.
for header, package in reversed(list(zip(headers, packages))):
    # An explicit tag name is the author's choice, and release-plz reads it as given.
    if package.get("git_only") and package["name"] not in names_at_tag and "git_tag_name" not in package:
        text = f'{text[: header.end()]}git_tag_name = "{{{{ package }}}}-v{{{{ version }}}}"\n{text[header.end() :]}'
open(out, "w").write(text)
PY

if ! output="$("$release_plz" update --config "$config" 2>&1)"; then
  printf '%s\n' "$output" >&2
  fail "release-plz could not decide the next version" "fix what it reports above (release-plz.toml, or a v$before tag missing from this clone)"
fi
after="$(workspace_version)"

record() { # <the proposal>
  { mkdir -p target && printf '%s\n' "$1" >target/release-proposal; } ||
    fail "could not write target/release-proposal" "check the checkout's permissions"
}
move_manifests() { # <version>
  bash scripts/set-version.sh "$1" >/dev/null ||
    fail "scripts/set-version.sh could not move every manifest to $1" "fix what it reports above, restore the checkout (git checkout -- .) and rerun"
}

IFS=. read -r major minor patch <<<"$before"
bump() { # <minor|patch>
  if [ "$1" = minor ]; then echo "$major.$((minor + 1)).0"; else echo "$major.$minor.$((patch + 1))"; fi
}
# release-plz's level, by the pre-1.0 policy (docs/releasing.md): a minor or a patch.
if [ "$after" = "$before" ]; then
  proposed=""
elif [ "$after" = "$(bump minor)" ]; then
  proposed="minor"
elif [ "$after" = "$(bump patch)" ]; then
  proposed="patch"
else
  fail "release-plz proposed $after after $before, neither the next minor nor the next patch" "check release-plz.toml's version policy against docs/releasing.md"
fi

# The Nx projects release-targets.toml publishes: the project beside each manifest.
published="$(python3 -c '
import json, pathlib, sys, tomllib
with open("release-targets.toml", "rb") as f:
    targets = tomllib.load(f).get("target")
if not isinstance(targets, list) or not targets:
    sys.exit("release-targets.toml declares no [[target]]")
root = pathlib.Path.cwd()
for target in targets:
    manifest = target.get("manifest") if isinstance(target, dict) else None
    if not isinstance(manifest, str) or not manifest:
        sys.exit(f"a [[target]] has manifest = {manifest!r}")
    project = (root / manifest).resolve().parent / "project.json"
    if root not in project.parents:
        sys.exit(f"the manifest {manifest!r} is outside this repository")
    with open(project) as f:
        name = json.load(f).get("name")
    if not isinstance(name, str) or not name or "\n" in name:
        sys.exit(f"{project.relative_to(root)} has name = {name!r}")
    print(name)
')" || fail "could not name the Nx project of each release-targets.toml target (reason above)" "give each target's manifest directory a project.json with a name"
releasing="$(python3 -c '
import tomllib
with open("release-plz.toml", "rb") as f:
    print(tomllib.load(f)["workspace"]["release_commits"])
')" || fail "could not read release_commits from release-plz.toml (reason above)" "restore its [workspace] release_commits"

affects_published() { # <base> <head>
  local affected
  affected="$(NX_DAEMON=false bunx nx show projects --affected --base="$1" --head="$2" --json 2>&1)" || {
    printf '%s\n' "$affected" >&2
    fail "nx could not name the projects affected between $1 and $2" "fix what it reports above (just bootstrap installs the workspace)"
  }
  local verdict
  verdict="$(jq -r --arg published "$published" '
    if type == "array" and all(.[]; type == "string")
    then ($published | split("\n")) as $p | any(.[]; . as $name | $p | index($name))
    else error("not an array of project names") end' <<<"$affected" 2>&1)" || {
    printf '%s\n' "$affected" "$verdict" >&2
    fail "nx's answer for the projects affected between $1 and $2 is not a JSON array of project names (it and jq's reason are above)" "run \`NX_DAEMON=false bunx nx show projects --affected --base=$1 --head=$2 --json\` and fix what it prints beside the array"
  }
  [ "$verdict" = true ]
}

# Nx's level, over the whole window: a minor is the most a pre-1.0 release takes.
level=""
if affects_published "$tag" HEAD; then
  commits="$(git rev-list --reverse --no-merges "$tag..HEAD")" || fail "git could not list the commits since $tag" "fetch the full history (git fetch --unshallow)"
  while read -r commit; do
    [ -n "$commit" ] || continue
    message="$(git log -1 --format=%B "$commit")" || fail "git could not read commit $commit" "repair the checkout (git fsck)"
    subject="${message%%$'\n'*}"
    grep -Eq -- "$releasing" <<<"$subject" || continue
    affects_published "$commit^" "$commit" || continue
    if grep -Eq '^feat|^[a-z]+(\([^)]*\))?!:' <<<"$subject" || grep -q '^BREAKING CHANGE:' <<<"$message"; then
      level="minor"
      break
    elif [ -z "$level" ]; then
      level="patch"
    fi
  done <<<"$commits"
fi

# release-plz's version stands unless Nx's level is greater.
if [ -n "$proposed" ] && { [ "$proposed" = minor ] || [ "$level" != minor ]; }; then
  move_manifests "$after"
  record "release-plz $after"
  echo "prepare-release-version: every manifest moved from $before to $after"
  exit 0
fi
if [ -z "$level" ]; then
  record none
  echo "prepare-release-version: nothing proposes a release; every manifest stays at $before"
  exit 0
fi
next="$(bump "$level")"
# What release-plz wrote is at the lower level: the section and manifests below replace it.
# The restore's failure is untested: the tree was clean on entry, so only a broken checkout
# (which every earlier git call here would have refused) fails it, and no fixture builds one.
if [ -n "$proposed" ]; then
  restored="$(git checkout -- . 2>&1)" || {
    printf '%s\n' "$restored" >&2
    fail "git could not restore the files release-plz wrote at $after" "restore the checkout (git checkout -- .) and rerun"
  }
fi

# The section release-plz would have written, from its own grouping.
python3 - "$tag" "$next" <<'PY' || fail "could not write $next's CHANGELOG.md section (reason above)" "restore CHANGELOG.md and release-plz.toml's [changelog] from git"
import datetime, re, subprocess, sys, tomllib
from pathlib import Path

tag, version = sys.argv[1:]
with open("release-plz.toml", "rb") as f:
    config = tomllib.load(f)
repo = config["workspace"]["repo_url"]
parsers = config["changelog"]["commit_parsers"]
# release-plz's own reading: commits newest first, a group per parser in name order,
# and a breaking change (a `!` or a BREAKING CHANGE footer) marked.
log = subprocess.run(
    ["git", "log", "--no-merges", "--format=%s%x1f%b%x1e", f"{tag}..HEAD"],
    check=True, capture_output=True, text=True,
).stdout
groups: dict[str, list[str]] = {}
for entry in filter(None, (e.strip("\n") for e in log.split("\x1e"))):
    subject, _, body = entry.partition("\x1f")
    parser = next((p for p in parsers if re.search(p["message"], subject)), None)
    parsed = re.fullmatch(r"[a-z]+(?:\(([^)]*)\))?(!)?: (.*)", subject)
    if parser is None or parser.get("skip") or parsed is None:
        continue
    scope, bang, text = parsed.groups()
    text = re.sub(r"\(#(\d+)\)$", rf"([#\1]({repo}/pull/\1))", text)
    if bang or re.search(r"^BREAKING CHANGE:", body, re.M):
        text = f"[**breaking**] {text}"
    groups.setdefault(parser["group"], []).append(f"- *({scope})* {text}" if scope else f"- {text}")
# The UTC date, as release-plz stamps its own sections: the two paths must agree in any zone.
today = datetime.datetime.now(datetime.timezone.utc).date().isoformat()
section = f"## [{version}]({repo}/compare/{tag}...v{version}) - {today}\n"
for group in sorted(groups):
    section += f"\n### {group}\n\n" + "\n".join(groups[group]) + "\n"
path = Path("CHANGELOG.md")
head, sep, rest = path.read_text().partition("\n## ")
if not sep:
    sys.exit("CHANGELOG.md has no release section to write above")
path.write_text(f"{head}\n{section}{sep}{rest}")
PY
move_manifests "$next"
if [ -n "$proposed" ]; then
  # `release-plz release-pr` takes the crates' version from the workspace and opens the pull request.
  record "release-plz $next"
  echo "prepare-release-version: every manifest moved from $before to $next, the level a published SDK or plugin change raised release-plz's $after to"
else
  record "nx $next"
  echo "prepare-release-version: every manifest moved from $before to $next, for a release Nx selected (no crate changed)"
fi
