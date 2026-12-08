"""Stage an archive and verify all package identities and binary payloads.

Exit codes: 0 verified; 1 a product, package or payload failed verification;
2 invalid invocation.
"""

import base64
import csv
import hashlib
import io
import json
import re
import struct
import sys
import tarfile
import tomllib
import zipfile
from dataclasses import asdict, dataclass
from email.parser import Parser
from pathlib import Path
from typing import NamedTuple, NewType

VERSION = re.compile(r"^\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?$")

# A declared Rust target triple, the release.yml job that builds it, a lockstep
# release version and a hex SHA-256.
Target = NewType("Target", str)
JobId = NewType("JobId", str)
Version = NewType("Version", str)
Sha256 = NewType("Sha256", str)


def require(condition: bool, reason: str) -> None:
    if not condition:
        raise ValueError(reason)


def text(value: object, where: str) -> str:
    if not isinstance(value, str) or not value:
        raise ValueError(f"{where} must be a nonempty string")
    return value


def string_array(value: object, where: str) -> tuple[str, ...]:
    if not isinstance(value, list):
        raise TypeError(f"{where} must be an array")
    return tuple(text(item, where) for item in value)


PLATFORM_GRAMMAR = {
    "target": re.compile(r"[A-Za-z0-9_]+(?:-[A-Za-z0-9_]+)+"),
    "runner": re.compile(r"[a-z0-9][a-z0-9.-]*"),
    "job": re.compile(r"build-[a-z0-9]+(?:-[a-z0-9]+)*"),
    "bin": re.compile(r"skilltest(?:\.exe)?"),
    "wheel_tag": re.compile(r"[a-z0-9_]+"),
    "npm_package": re.compile(r"@skill-test/cli-[a-z0-9]+-[a-z0-9]+"),
    "npm_dir": re.compile(r"cli-[a-z0-9]+-[a-z0-9]+"),
}


@dataclass(frozen=True)
class Platform:
    target: Target
    runner: str
    job: JobId
    bin: str
    wheel_tag: str
    npm_package: str
    npm_dir: str

    @classmethod
    def parse(cls, raw: object) -> "Platform":
        require(isinstance(raw, dict), "platform must be a table")
        if not isinstance(raw, dict):
            raise TypeError("platform must be a table")
        names = (
            "target",
            "runner",
            "job",
            "bin",
            "wheel_tag",
            "npm_package",
            "npm_dir",
        )
        values = [raw.get(key) for key in names]
        require(
            all(isinstance(v, str) and v for v in values), "missing platform fields"
        )
        require(set(raw) == set(names), "unexpected platform fields")
        # Target, bin, wheel tag and npm directory name staged paths, so each is
        # held to its identifier grammar before any path is joined from it.
        for key, grammar in PLATFORM_GRAMMAR.items():
            require(
                bool(grammar.fullmatch(text(raw.get(key), key))),
                f"invalid platform {key}: {raw.get(key)!r}",
            )
        return cls(
            Target(text(raw.get("target"), "target")),
            text(raw.get("runner"), "runner"),
            JobId(text(raw.get("job"), "job")),
            *(text(raw.get(key), key) for key in names[3:]),
        )


@dataclass(frozen=True)
class NpmIdentity:
    name: str
    version: Version
    cpu: tuple[str, ...]
    os: tuple[str, ...]

    @classmethod
    def parse(cls, raw: object) -> "NpmIdentity":
        if not isinstance(raw, dict):
            raise TypeError("npm manifest must be an object")
        name = text(raw.get("name"), "npm name")
        version = text(raw.get("version"), "npm version")
        cpu = string_array(raw.get("cpu"), "npm CPU")
        os = string_array(raw.get("os"), "npm OS")
        require(name.startswith("@skill-test/cli-"), "invalid npm name")
        require(bool(VERSION.fullmatch(version)), "invalid npm version")
        require(cpu in (("x64",), ("arm64",)), "invalid npm CPU")
        require(os in (("linux",), ("darwin",), ("win32",)), "invalid npm OS")
        return cls(name, Version(version), tuple(cpu), tuple(os))


@dataclass(frozen=True)
class PayloadDigests:
    archive: Sha256
    wheel: Sha256
    npm: Sha256


@dataclass(frozen=True)
class PayloadEvidence:
    target: Target
    version: Version
    binary_sha256: Sha256
    payload_sha256: PayloadDigests
    archive: str
    wheel: str
    npm: str


def digest(data: bytes) -> Sha256:
    return Sha256(hashlib.sha256(data).hexdigest())


def release_version() -> Version:
    value = tomllib.loads(Path("Cargo.toml").read_text())["workspace"]["package"][
        "version"
    ]
    version = text(value, "manifest version")
    require(bool(VERSION.fullmatch(version)), "invalid manifest version")
    return Version(version)


def asset_name(platform: Platform) -> str:
    return f"skilltest-{platform.target}" + (
        ".zip" if "windows" in platform.target else ".tar.gz"
    )


CHECKSUM_NAMES = Path("scripts/release-checksums.txt")
CHECKSUM_NAME = re.compile(r"skilltest-[A-Za-z0-9_.-]+\.sha256")


def checksum_names(platform: Platform) -> tuple[str, ...]:
    """The checksum files scripts/release-checksums.txt declares for an archive."""
    names = tuple(
        line.replace("{asset}", asset_name(platform)).replace(
            "{target}", platform.target
        )
        for line in (raw.strip() for raw in CHECKSUM_NAMES.read_text().splitlines())
        if line and not line.startswith("#")
    )
    require(bool(names), f"{CHECKSUM_NAMES} names no checksum file")
    # Each name is joined onto the staging directory, so it must be one plain,
    # unique file name with every placeholder filled.
    require(
        all(CHECKSUM_NAME.fullmatch(name) for name in names)
        and len(set(names)) == len(names),
        f"{CHECKSUM_NAMES} declares an invalid or duplicate checksum name: {names}",
    )
    return names


class NpmPlatform(NamedTuple):
    cpu: tuple[str, ...]
    os: tuple[str, ...]


def npm_platform(target: Target) -> NpmPlatform:
    """The cpu and os fields an npm carrier for a declared target must state."""
    cpu = ("x64" if target.startswith("x86_64") else "arm64",)
    match target.split("-"):
        case [_, "apple", "darwin"]:
            return NpmPlatform(cpu, ("darwin",))
        case [_, "pc", "windows", "msvc"]:
            return NpmPlatform(cpu, ("win32",))
        case [_, "unknown", "linux", "gnu"]:
            return NpmPlatform(cpu, ("linux",))
        case _:
            raise ValueError("unsupported npm target")


def staged_binary(platform: Platform, directory: Path) -> bytes:
    """The binary a staged archive carries, after its checksum and contents agree."""
    asset = asset_name(platform)
    released = directory / asset
    require(released.is_file(), f"missing staged archive: {released}")
    expected = f"{digest(released.read_bytes())}  {asset}\n"
    for name in checksum_names(platform):
        require(
            (directory / name).is_file(), f"missing staged checksum: {directory / name}"
        )
        require(
            (directory / name).read_text() == expected,
            f"staged archive checksum differs: {name}",
        )
    if asset.endswith(".zip"):
        with zipfile.ZipFile(released) as packed:
            require(packed.namelist() == [platform.bin], "unexpected archive contents")
            return packed.read(platform.bin)
    with tarfile.open(released) as packed:
        members = packed.getmembers()
        require(
            len(members) == 1
            and members[0].name == platform.bin
            and members[0].isfile(),
            "unexpected archive contents",
        )
        payload = packed.extractfile(members[0])
        if payload is None:
            raise ValueError("archive binary missing")
        return payload.read()


def require_wheel_tags(wheel: zipfile.ZipFile, platform: Platform) -> None:
    """A platform wheel declares exactly its own platform tag."""
    names = [n for n in wheel.namelist() if n.endswith(".dist-info/WHEEL")]
    require(len(names) == 1, "invalid wheel tags: expected one WHEEL file")
    headers = Parser().parsestr(wheel.read(names[0]).decode())
    require(
        headers.get_all("Wheel-Version", []) == ["1.0"]
        and headers.get_all("Tag", []) == [f"py3-none-{platform.wheel_tag}"],
        f"invalid wheel tags: expected only py3-none-{platform.wheel_tag}",
    )


SDK_SOURCE = Path("sdks/python/skilltest_sdk")


class RecordEntry(NamedTuple):
    """One wheel RECORD row's integrity fields (empty for RECORD itself)."""

    hash: str
    size: str


def require_wheel_payload(
    wheel: zipfile.ZipFile, platform: Platform, version: Version
) -> None:
    """A platform wheel holds exactly the SDK's source files, byte for byte, its
    one binary and its three dist-info files, each matching its RECORD hash."""
    infos = wheel.infolist()
    names = [info.filename for info in infos]
    require(len(names) == len(set(names)), "duplicate wheel member")
    require(not any(info.is_dir() for info in infos), "wheel holds a directory entry")
    sources = {
        f"skilltest_sdk/{path.relative_to(SDK_SOURCE).as_posix()}": path
        for path in SDK_SOURCE.rglob("*")
        if path.is_file()
        and "__pycache__" not in path.parts
        and "_bin" not in path.parts
    }
    dist_info = f"skilltest_sdk-{version}.dist-info"
    expected = {
        *sources,
        f"skilltest_sdk/_bin/{platform.bin}",
        f"{dist_info}/METADATA",
        f"{dist_info}/WHEEL",
        f"{dist_info}/RECORD",
    }
    extra = sorted(set(names) - expected)
    missing = sorted(expected - set(names))
    require(
        not extra and not missing,
        f"unexpected wheel members: extra {extra}, missing {missing}",
    )
    # Windows runners check sources out with CRLF line endings, so the Windows
    # wheels carry them; compare content with line endings normalized.
    for name, path in sources.items():
        require(
            wheel.read(name).replace(b"\r\n", b"\n")
            == path.read_bytes().replace(b"\r\n", b"\n"),
            f"wheel module differs from source: {name}",
        )
    record = f"{dist_info}/RECORD"
    recorded: dict[str, RecordEntry] = {}
    for row in csv.reader(io.StringIO(wheel.read(record).decode())):
        require(len(row) == 3, "invalid wheel RECORD row")
        require(row[0] not in recorded, f"duplicate wheel RECORD row: {row[0]}")
        recorded[row[0]] = RecordEntry(row[1], row[2])
    require(
        set(recorded) == set(names), "wheel RECORD does not list exactly its members"
    )
    require(recorded[record] == RecordEntry("", ""), "wheel RECORD hashes itself")
    for name in names:
        if name == record:
            continue
        data = wheel.read(name)
        hashed = base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=")
        require(
            recorded[name] == RecordEntry(f"sha256={hashed.decode()}", str(len(data))),
            f"wheel RECORD hash differs: {name}",
        )


def require_npm_members(packed: tarfile.TarFile, platform: Platform) -> None:
    """An npm carrier holds exactly its manifest and binary, once each, as files."""
    members = packed.getmembers()
    names = [member.name for member in members]
    require(
        len(names) == len(set(names))
        and set(names) == {"package/package.json", f"package/bin/{platform.bin}"}
        and all(member.isfile() for member in members),
        "unexpected npm contents",
    )


def require_source_manifest(packed: bytes, source: Path) -> None:
    """A packed carrier manifest is its checked-in source, field for field."""
    require(
        json.loads(packed) == json.loads(source.read_text()),
        f"packed npm manifest differs from source: {source}",
    )


def check_carriers(platforms: list[Platform], products: Path) -> None:
    """Hold every staged npm carrier to its declared identity and archive binary."""
    version = release_version()
    expected_carriers = set()
    for platform in platforms:
        directory = products / platform.target
        carriers = list(directory.glob("skill-test-cli-*.tgz"))
        require(
            len(carriers) == 1,
            f"missing or ambiguous npm carrier for {platform.target}; restage release products",
        )
        expected_carriers.add(carriers[0])
        binary_data = staged_binary(platform, directory)
        with tarfile.open(carriers[0]) as packed:
            require_npm_members(packed, platform)
            manifest_stream = packed.extractfile("package/package.json")
            payload = packed.extractfile(f"package/bin/{platform.bin}")
            if manifest_stream is None or payload is None:
                raise ValueError("npm carrier member missing")
            manifest_bytes = manifest_stream.read()
            manifest = NpmIdentity.parse(json.loads(manifest_bytes))
            require(
                (
                    manifest.name,
                    manifest.version,
                    NpmPlatform(manifest.cpu, manifest.os),
                )
                == (platform.npm_package, version, npm_platform(platform.target)),
                f"packed carrier identity differs from declared target/version: {carriers[0]}",
            )
            require_source_manifest(
                manifest_bytes,
                Path("sdks/typescript/platforms") / platform.npm_dir / "package.json",
            )
            require(payload.read() == binary_data, "npm binary differs")
    require(
        set(products.rglob("*.tgz")) == expected_carriers,
        "unexpected staged npm carrier",
    )


def main() -> None:
    check_wheels = len(sys.argv) >= 3 and sys.argv[1] == "--check-wheels"
    carriers = len(sys.argv) >= 3 and sys.argv[1] == "--check-carriers"
    if not (check_wheels or carriers or len(sys.argv) == 5):
        print(
            "release product: usage: <target> <binary> <output-dir> <npm-package-dir>, "
            "--check-wheels <products-dir> [<target>...] or "
            "--check-carriers <products-dir> [<target>...]",
            file=sys.stderr,
        )
        sys.exit(2)
    records = tomllib.loads(Path("release-platforms.toml").read_text()).get("platform")
    if not isinstance(records, list):
        raise TypeError("release platforms must be an array")
    platforms = [Platform.parse(raw) for raw in records]
    require(
        len({p.target for p in platforms}) == len(platforms),
        "duplicate platform target",
    )
    if check_wheels or carriers:
        # One release job stages only its own targets; none named means all.
        staged = sys.argv[3:]
        for target in staged:
            require(
                any(p.target == target for p in platforms),
                f"undeclared release target: {target}",
            )
        if staged:
            platforms = [p for p in platforms if p.target in staged]
    if carriers:
        check_carriers(platforms, Path(sys.argv[2]))
        return
    if check_wheels:
        version = release_version()
        expected_wheels = set()
        for platform in platforms:
            expected = (
                Path(sys.argv[2])
                / platform.target
                / f"skilltest_sdk-{version}-py3-none-{platform.wheel_tag}.whl"
            )
            expected_wheels.add(expected)
            require(expected.is_file(), f"missing staged platform wheel: {expected}")
            binary_data = staged_binary(platform, expected.parent)
            with zipfile.ZipFile(expected) as archive:
                names = archive.namelist()
                require(len(names) == len(set(names)), "duplicate wheel member")
                require(
                    not any("_bin/skilltest-fake-provider" in name for name in names),
                    "wheel contains fake provider",
                )
                require(
                    archive.read(f"skilltest_sdk/_bin/{platform.bin}") == binary_data,
                    "wheel binary differs",
                )
                require_wheel_tags(archive, platform)
                metadata_names = [
                    name
                    for name in archive.namelist()
                    if name.endswith(".dist-info/METADATA")
                ]
                require(len(metadata_names) == 1, f"invalid wheel metadata: {expected}")
                headers = Parser().parsestr(archive.read(metadata_names[0]).decode())
                require(
                    headers.get_all("Name", []) == ["skilltest-sdk"]
                    and headers.get_all("Version", []) == [version],
                    f"invalid staged wheel identity: {expected}",
                )
                require_wheel_payload(archive, platform, version)
        require(
            set(Path(sys.argv[2]).rglob("*.whl")) == expected_wheels,
            "unexpected staged wheel",
        )
        return
    target, binary_arg, output, package = sys.argv[1:]
    platform = next((p for p in platforms if p.target == target), None)
    if platform is None:
        raise ValueError(f"undeclared release target: {target}")
    require(
        platform.bin == ("skilltest.exe" if "windows" in target else "skilltest"),
        "wrong binary filename",
    )
    require(Path(package).name == platform.npm_dir, "wrong staged npm directory")
    binary = Path(binary_arg)
    require(
        binary.is_file() and not binary.is_symlink(), "binary must be a regular file"
    )
    data = binary.read_bytes()
    match target.split("-"):
        case [arch, "apple", "darwin"] if arch in ("x86_64", "aarch64"):
            cpu = struct.unpack("<I", data[4:8])[0]
            require(
                data[:4] == b"\xcf\xfa\xed\xfe"
                and cpu == (0x01000007 if target.startswith("x86_64") else 0x0100000C),
                "wrong Mach-O architecture",
            )
        case [arch, "unknown", "linux", "gnu"] if arch in ("x86_64", "aarch64"):
            require(
                data[:4] == b"\x7fELF"
                and struct.unpack("<H", data[18:20])[0]
                == (62 if target.startswith("x86_64") else 183),
                "wrong ELF architecture",
            )
        case [arch, "pc", "windows", "msvc"] if arch in ("x86_64", "aarch64"):
            offset = struct.unpack("<I", data[60:64])[0]
            require(
                data[:2] == b"MZ"
                and data[offset : offset + 4] == b"PE\0\0"
                and struct.unpack("<H", data[offset + 4 : offset + 6])[0]
                == (0x8664 if target.startswith("x86_64") else 0xAA64),
                "wrong PE architecture",
            )
        case _:
            raise ValueError("unsupported declared binary target")
    out = Path(output)
    version = release_version()
    (wheel,) = out.glob(f"skilltest_sdk-{version}-py3-none-{platform.wheel_tag}.whl")
    with zipfile.ZipFile(wheel) as z:
        wheel_data = z.read(f"skilltest_sdk/_bin/{platform.bin}")
        require(wheel_data == data, "wheel binary differs")
        require(
            not any("_bin/skilltest-fake-provider" in name for name in z.namelist()),
            "wheel contains fake provider",
        )
        (metadata,) = [n for n in z.namelist() if n.endswith(".dist-info/METADATA")]
        headers = Parser().parsestr(z.read(metadata).decode())
        require(headers.get_all("Version", []) == [version], "wrong wheel version")
        require(
            headers.get_all("Name", []) == ["skilltest-sdk"], "wrong wheel identity"
        )
        require_wheel_tags(z, platform)
        require_wheel_payload(z, platform, version)

    (packed,) = out.glob("skill-test-cli-*.tgz")
    with tarfile.open(packed) as t:
        require_npm_members(t, platform)
        payload = t.extractfile(f"package/bin/{platform.bin}")
        if payload is None:
            raise ValueError("npm binary missing")
        npm_data = payload.read()
        require(npm_data == data, "npm binary differs")
        manifest_stream = t.extractfile("package/package.json")
        if manifest_stream is None:
            raise ValueError("npm manifest missing")
        manifest_bytes = manifest_stream.read()
        manifest = NpmIdentity.parse(json.loads(manifest_bytes))
        source = NpmIdentity.parse(
            json.loads((Path(package) / "package.json").read_text())
        )
        require(manifest == source, "packed npm identity differs from source")
        require_source_manifest(manifest_bytes, Path(package) / "package.json")
        require(
            manifest.name == platform.npm_package and manifest.version == version,
            "wrong npm identity/version",
        )
        expected = npm_platform(platform.target)
        require(manifest.cpu == expected.cpu, "wrong npm architecture")
        require(manifest.os == expected.os, "wrong npm OS")
    asset = asset_name(platform)
    archive = out / asset
    if asset.endswith(".zip"):
        with zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED) as z:
            z.write(binary, platform.bin)
        with zipfile.ZipFile(archive) as z:
            archive_data = z.read(platform.bin)
    else:
        with tarfile.open(archive, "w:gz") as t:
            t.add(binary, arcname=platform.bin, recursive=False)
        with tarfile.open(archive) as t:
            archived_binary = t.extractfile(platform.bin)
            if archived_binary is None:
                raise ValueError("archive binary missing")
            archive_data = archived_binary.read()
    require(archive_data == data, "archive binary differs")
    for name in checksum_names(platform):
        (out / name).write_text(f"{digest(archive.read_bytes())}  {asset}\n")
    evidence = PayloadEvidence(
        platform.target,
        version,
        digest(data),
        PayloadDigests(
            archive=digest(archive_data),
            wheel=digest(wheel_data),
            npm=digest(npm_data),
        ),
        asset,
        wheel.name,
        packed.name,
    )
    (out / "payload.json").write_text(json.dumps(asdict(evidence), indent=2) + "\n")
    print(f"release product ({target}): archive/wheel/npm payloads agree")


if __name__ == "__main__":
    try:
        main()
    except (
        ValueError,
        KeyError,
        StopIteration,
        OSError,
        struct.error,
        TypeError,
        zipfile.BadZipFile,
        tarfile.TarError,
    ) as error:
        sys.exit(
            f"release product: {error}; rebuild the declared target and restage its products"
        )
