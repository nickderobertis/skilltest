"""The release's wheel scripts build one correctly tagged wheel per platform.

``publish.yml``'s PyPI job runs ``scripts/build-python-dist.sh`` over the
per-target binaries, which calls ``scripts/build-python-wheel.sh`` once per
target, then builds the pure wheel and sdist. These tests run those scripts
as the job does — over a scratch copy of the uv workspace, so nothing is
written into this tree — with a stand-in file per target, and read the zips:
each platform wheel must carry its platform tag and exactly its bundled binary
(``skilltest.exe`` on Windows, the name the runner resolves there), and the pure
wheel and sdist must still be produced, carrying no binary.

The rest install the host's platform wheel, built around the real CLI, into a
fresh environment and drive ``scripts/verify_bundled.py`` — the check the
Windows PR lane and the release-time install proof run — through its pass and
through each way it must refuse.
"""

from __future__ import annotations

import os
import platform
import shutil
import subprocess
import tomllib
import zipfile
from pathlib import Path
from typing import NamedTuple

import pytest

REPO_ROOT = Path(__file__).resolve().parents[3]
# The SDK whose packaging scripts and install proof these tests drive.
PROJECT = REPO_ROOT / "sdks" / "python"
# Every uv workspace member, so a scratch copy of the workspace resolves.
MEMBERS = tuple(
    tomllib.loads((REPO_ROOT / "pyproject.toml").read_text())["tool"]["uv"]["workspace"]["members"]
)
PACKAGING = ("build-python-dist.sh", "build-python-wheel.sh")
VERIFY = PROJECT / "scripts" / "verify_bundled.py"
SKILLS = REPO_ROOT / "tests" / "fixtures" / "skills"


class Platform(NamedTuple):
    """One platform the release ships a wheel for (release-platforms.toml)."""

    target: str
    wheel_tag: str
    exe: str


class Host(NamedTuple):
    system: str
    machine: str


# Read from the declaration, so a platform added there is built and checked here.
PLATFORMS = tuple(
    Platform(p["target"], p["wheel_tag"], p["bin"])
    for p in tomllib.loads((REPO_ROOT / "release-platforms.toml").read_text())["platform"]
)
_BY_TARGET = {p.target: p for p in PLATFORMS}

HOST_PLATFORMS = {
    Host("Linux", "x86_64"): _BY_TARGET["x86_64-unknown-linux-gnu"],
    Host("Linux", "aarch64"): _BY_TARGET["aarch64-unknown-linux-gnu"],
    Host("Darwin", "arm64"): _BY_TARGET["aarch64-apple-darwin"],
}


# llmlint: ignore[code_lands_in_the_domain_that_owns_it] the scripts package this member's wheel
def run(
    command: list[str], cwd: Path, env: dict[str, str] | None = None
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(command, cwd=cwd, capture_output=True, text=True, env=env)


def copy_workspace(scratch: Path) -> None:
    """The uv workspace root, every member's tracked files and the packaging
    scripts — what the scripts read — so their builds cannot touch this tree."""
    for name in ("pyproject.toml", "uv.lock"):
        shutil.copy(REPO_ROOT / name, scratch / name)
    listed = subprocess.run(
        ["git", "ls-files", "-z", *MEMBERS], cwd=REPO_ROOT, check=True, capture_output=True
    )
    for name in filter(None, listed.stdout.decode().split("\0")):
        destination = scratch / name
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy(REPO_ROOT / name, destination)
    (scratch / "scripts").mkdir()
    for script in PACKAGING:
        shutil.copy(REPO_ROOT / "scripts" / script, scratch / "scripts" / script)


def bin_members(wheel: Path) -> dict[str, bytes]:
    with zipfile.ZipFile(wheel) as zf:
        return {n: zf.read(n) for n in zf.namelist() if n.startswith("skilltest_sdk/_bin/")}


def wheel_tags(wheel: Path) -> list[str]:
    with zipfile.ZipFile(wheel) as zf:
        (meta,) = [n for n in zf.namelist() if n.endswith(".dist-info/WHEEL")]
        lines = zf.read(meta).decode().splitlines()
    return [line.removeprefix("Tag: ") for line in lines if line.startswith("Tag: ")]


# Not a marker-deselected tier: this runs unconditionally in the project's `test`
# target, which is its whole test tier by design; the builds are local (`uv build`,
# `uvx wheel`), as in test_wheel_typed.py.
# llmlint: ignore-block[shell_test_tiers_stay_split] the scripts belong to skilltest-scripts, but every test, fixture and helper below builds or installs this member's own wheel with them, so they run in its own tier  # noqa: E501
# llmlint: ignore[test_tiers_split_by_project_not_by_marker] the scripts belong to skilltest-scripts, but they package this member's wheel, so they run in its own tier  # noqa: E501
def test_dist_builds_a_tagged_wheel_per_platform_plus_pure_wheel_and_sdist(
    tmp_path: Path,
) -> None:
    copy_workspace(tmp_path)
    binaries = tmp_path / "artifacts"
    for plat in PLATFORMS:
        stand_in = binaries / f"skilltest-{plat.target}" / plat.exe
        stand_in.parent.mkdir(parents=True)
        stand_in.write_bytes(f"stand-in for {plat.target}".encode())
    out = tmp_path / "out"

    built = run(["bash", "scripts/build-python-dist.sh", "artifacts", str(out)], tmp_path)
    assert built.returncode == 0, built.stderr
    assert f"{len(PLATFORMS)} platform wheel(s)" in built.stdout, built.stdout

    wheels = sorted(out.glob("*.whl"))
    by_tag = {w.name.rsplit("-", 1)[1].removesuffix(".whl"): w for w in wheels}
    assert sorted(by_tag) == sorted([p.wheel_tag for p in PLATFORMS] + ["any"]), wheels
    for plat in PLATFORMS:
        wheel = by_tag[plat.wheel_tag]
        assert wheel_tags(wheel) == [f"py3-none-{plat.wheel_tag}"], wheel.name
        assert bin_members(wheel) == {
            f"skilltest_sdk/_bin/{plat.exe}": f"stand-in for {plat.target}".encode()
        }, wheel.name

    assert bin_members(by_tag["any"]) == {}, "the pure wheel must bundle no binary"
    assert len(list(out.glob("skilltest_sdk-*.tar.gz"))) == 1, sorted(out.iterdir())
    assert not (tmp_path / "sdks/python/skilltest_sdk/_bin").exists(), "the build must clean _bin"


def test_wheel_script_refuses_a_target_with_no_platform_tag(tmp_path: Path) -> None:
    copy_workspace(tmp_path)
    stand_in = tmp_path / "skilltest"
    stand_in.write_bytes(b"stand-in")

    ran = run(
        ["bash", "scripts/build-python-wheel.sh", "x86_64-unknown-freebsd", str(stand_in), "out"],
        tmp_path,
    )

    assert ran.returncode == 2, ran.stderr
    assert "unsupported target: x86_64-unknown-freebsd" in ran.stderr
    assert not (tmp_path / "out").exists()


def fresh_install(scratch: Path, wheel: Path) -> Path:
    """Install `wheel` into a new environment that owns its files: copied, never
    hardlinked from uv's cache, so a journey that damages its install damages
    only its own."""
    venv = scratch / "consumer"
    python = str(venv / "bin" / "python")
    for command in (
        ["uv", "venv", "--quiet", str(venv)],
        ["uv", "pip", "install", "--quiet", "--link-mode", "copy", "--python", python, str(wheel)],
    ):
        done = run(command, scratch)
        assert done.returncode == 0, done.stderr
    return venv / "bin" / "python"


def consumer_env(extra_path: Path | None = None) -> dict[str, str]:
    """The caller's environment without the gate's SKILLTEST_BIN, as a consumer has."""
    env = {k: v for k, v in os.environ.items() if k not in ("SKILLTEST_BIN", "VIRTUAL_ENV")}
    if extra_path is not None:
        env["PATH"] = f"{extra_path}{os.pathsep}{env.get('PATH', '')}"
    return env


class Consumer(NamedTuple):
    python: Path
    version: str
    wheel: Path


@pytest.fixture(scope="module")
def consumer(tmp_path_factory: pytest.TempPathFactory) -> Consumer:
    """The host's platform wheel, built by the release script around the CLI the
    project's test target exports as SKILLTEST_BIN, installed fresh."""
    cli = os.environ.get("SKILLTEST_BIN")
    assert cli and Path(cli).is_file(), "run through the project's test target"
    plat = HOST_PLATFORMS.get(Host(platform.system(), platform.machine()))
    if plat is None:
        pytest.fail(f"no release platform is mapped for {platform.system()}/{platform.machine()}")
    scratch = tmp_path_factory.mktemp("host-wheel")
    copy_workspace(scratch)
    built = run(["bash", "scripts/build-python-wheel.sh", plat.target, cli, "out"], scratch)
    assert built.returncode == 0, built.stderr
    (wheel,) = (scratch / "out").glob(f"*-py3-none-{plat.wheel_tag}.whl")
    version = subprocess.run([cli, "--version"], check=True, capture_output=True, text=True)
    return Consumer(
        fresh_install(scratch, wheel), version.stdout.strip().removeprefix("skilltest "), wheel
    )


def installed_package(python: Path) -> Path:
    found = run(
        [
            str(python),
            "-c",
            "import skilltest_sdk, sys; sys.stdout.write(skilltest_sdk.__path__[0])",
        ],
        REPO_ROOT,
        env=consumer_env(),
    )
    assert found.returncode == 0, found.stderr
    return Path(found.stdout)


def verify(
    python: Path, *args: str, env: dict[str, str] | None = None
) -> subprocess.CompletedProcess[str]:
    return run([str(python), str(VERIFY), *args], REPO_ROOT, env=env or consumer_env())


# llmlint: ignore[test_tiers_split_by_project_not_by_marker] the journey the Windows lane and release proof run, on this member's own tier  # noqa: E501
def test_installed_platform_wheel_runs_its_bundled_cli(consumer: Consumer) -> None:
    verified = verify(consumer.python, consumer.version, str(SKILLS / "greeter"))

    assert verified.returncode == 0, verified.stderr
    assert f"skilltest {consumer.version} bundled at" in verified.stdout, verified.stdout
    assert "_bin/skilltest" in verified.stdout, verified.stdout


def test_verify_refuses_a_bundle_of_another_release(consumer: Consumer) -> None:
    verified = verify(consumer.python, "9.9.9", str(SKILLS / "greeter"))

    assert verified.returncode == 1
    assert "not 'skilltest 9.9.9'" in verified.stderr
    assert "install skilltest-sdk==9.9.9" in verified.stderr


def test_verify_refuses_when_a_skilltest_on_path_could_answer(
    consumer: Consumer, tmp_path: Path
) -> None:
    impostor = tmp_path / "skilltest"
    impostor.write_text("#!/bin/sh\necho skilltest 0.0.0\n")
    impostor.chmod(0o755)

    verified = verify(
        consumer.python,
        consumer.version,
        str(SKILLS / "greeter"),
        env=consumer_env(extra_path=tmp_path),
    )

    assert verified.returncode == 1
    assert f"a skilltest is on PATH ({impostor})" in verified.stderr


def test_verify_refuses_a_skill_the_bundled_cli_finds_invalid(consumer: Consumer) -> None:
    verified = verify(consumer.python, consumer.version, str(SKILLS / "invalid"))

    assert verified.returncode == 1
    assert "missing a non-empty `description`" in verified.stderr


def test_verify_refuses_malformed_arguments(consumer: Consumer, tmp_path: Path) -> None:
    for args in ((consumer.version,), (consumer.version, str(tmp_path / "absent"))):
        verified = verify(consumer.python, *args)

        assert verified.returncode == 1, args
        assert "usage: verify_bundled.py <expected-version> <skill-dir>" in verified.stderr


def test_verify_refuses_a_bundled_binary_that_does_not_run(
    consumer: Consumer, tmp_path: Path
) -> None:
    """A bundle that cannot run on the host — the wrong target, or a damaged
    file — is refused with the exit it gave, not reported as a pass."""
    python = fresh_install(tmp_path, consumer.wheel)
    # llmlint: ignore-block[e2e_not_mocked] Fault injection, not a double of the subject: the
    # release verifier under test runs for real against a real installed wheel, and the script is
    # the broken bundle it must refuse — a state the real CLI cannot be asked to produce. The
    # passing journey above runs the real bundled CLI.
    bundled = installed_package(python) / "_bin" / "skilltest"
    bundled.write_text("#!/bin/sh\necho 'cannot execute binary file' >&2\nexit 126\n")
    # llmlint: ignore-end[e2e_not_mocked]

    verified = verify(python, consumer.version, str(SKILLS / "greeter"))

    assert verified.returncode == 1
    assert "--version exited 126 (cannot execute binary file)" in verified.stderr
    assert "rebuild the wheel for its target" in verified.stderr


def test_verify_refuses_an_sdk_that_resolves_past_its_bundle(
    consumer: Consumer, tmp_path: Path
) -> None:
    """An SDK whose resolution skips its own bundle — the regression this
    check exists for — is refused even though the bundle is present."""
    python = fresh_install(tmp_path, consumer.wheel)
    # llmlint: ignore-block[tests_mirror_real_usage] The subject is the release verifier, not the
    # SDK: editing the installed SDK injects the exact regression the verifier exists to catch,
    # which no public call can produce.
    runner = installed_package(python) / "runner.py"
    source = runner.read_text()
    assert 'return _bundled_bin() or "skilltest"' in source
    runner.write_text(source.replace('return _bundled_bin() or "skilltest"', 'return "skilltest"'))
    # llmlint: ignore-end[tests_mirror_real_usage]

    verified = verify(python, consumer.version, str(SKILLS / "greeter"))

    assert verified.returncode == 1
    assert "the SDK resolved 'skilltest' instead of its bundled" in verified.stderr


def test_verify_refuses_a_bundled_binary_that_cannot_start(
    consumer: Consumer, tmp_path: Path
) -> None:
    python = fresh_install(tmp_path, consumer.wheel)
    (installed_package(python) / "_bin" / "skilltest").write_bytes(b"\x00not an executable\n")

    verified = verify(python, consumer.version, str(SKILLS / "greeter"))

    assert verified.returncode == 1
    assert "does not start" in verified.stderr
    assert "rebuild the wheel for its target" in verified.stderr


def test_verify_refuses_when_validation_through_the_bundle_raises(
    consumer: Consumer, tmp_path: Path
) -> None:
    """A bundle that answers `--version` but crashes on real work is refused
    with what the SDK raised, not a traceback."""
    python = fresh_install(tmp_path, consumer.wheel)
    # llmlint: ignore-block[e2e_not_mocked] Fault injection, not a double of the subject: the
    # release verifier under test runs for real against a real installed wheel, and the script is
    # the bundle that answers --version and then crashes — a state the real CLI cannot be asked to
    # produce. The passing journey above runs the real bundled CLI.
    (installed_package(python) / "_bin" / "skilltest").write_text(
        f'#!/bin/sh\n[ "$1" = --version ] && {{ echo "skilltest {consumer.version}"; exit 0; }}\n'
        "echo 'internal error' >&2\nexit 7\n"
    )
    # llmlint: ignore-end[e2e_not_mocked]

    verified = verify(python, consumer.version, str(SKILLS / "greeter"))

    assert verified.returncode == 1
    assert "through the bundled CLI raised" in verified.stderr
    assert "rerun it by hand" in verified.stderr


def test_verify_refuses_an_environment_without_the_sdk(tmp_path: Path) -> None:
    venv = tmp_path / "empty"
    made = run(["uv", "venv", "--quiet", str(venv)], tmp_path)
    assert made.returncode == 0, made.stderr

    verified = verify(venv / "bin" / "python", "0.0.0", str(SKILLS / "greeter"))

    assert verified.returncode == 1
    assert "skilltest_sdk does not import" in verified.stderr
    assert "install skilltest-sdk into this environment" in verified.stderr


# llmlint: ignore[test_tiers_split_by_project_not_by_marker] the failure path of the journey above, on the same tier  # noqa: E501
def test_verify_refuses_the_pure_wheel_which_bundles_no_cli(tmp_path: Path) -> None:
    copy_workspace(tmp_path)
    out = tmp_path / "out"
    built = run(["uv", "build", "--wheel", "--out-dir", str(out)], tmp_path / "sdks/python")
    assert built.returncode == 0, built.stderr
    (wheel,) = out.glob("*-py3-none-any.whl")
    python = fresh_install(tmp_path, wheel)

    verified = verify(python, "0.0.0", str(SKILLS / "greeter"))

    assert verified.returncode == 1
    assert "carries no" in verified.stderr and "py3-none-any" in verified.stderr


# llmlint: ignore-end[shell_test_tiers_stay_split]
