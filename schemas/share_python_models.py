"""Make a generated Pydantic module reuse the models another one already owns.

Usage: share_python_models.py TARGET OWNER [OWNER ...]

datamodel-codegen writes every definition a schema reaches into its output, so
the stream module (`_stream.py`, from `stream.schema.json`) would otherwise
carry its own copies of `ToolEvent`, `Report`, `ReportError`, … — distinct
classes the public `skilltest_sdk.ToolEvent` and friends are not. This rewrites
TARGET to import each such model from the OWNER module (`_report.py`,
`_error.py`) that defines it, so a streamed event's `event` *is* a
`skilltest_sdk.ToolEvent`.

A shared name must be generated identically in both modules — they come from
the same Rust type, so a difference means the schemas diverged; that fails here
rather than silently picking one copy. Stdlib only; `scripts/gen-contract.sh`
runs it on its staging copy, so `just contract-check` holds the result.
"""

from __future__ import annotations

import ast
import sys
from dataclasses import dataclass
from pathlib import Path


@dataclass(frozen=True)
class Owner:
    """A generated module and the top-level definitions it already owns."""

    module: str
    defined: dict[str, ast.stmt]


def top_level_names(tree: ast.Module) -> dict[str, ast.stmt]:
    names: dict[str, ast.stmt] = {}
    for node in tree.body:
        match node:
            case ast.ClassDef(name=name):
                names[name] = node
            case ast.Assign(targets=[ast.Name(id=name)]):
                names[name] = node
            case _:
                pass
    return names


def main(argv: list[str]) -> int:
    if len(argv) < 3:
        print(
            "usage: share_python_models.py TARGET OWNER [OWNER ...]; "
            "run it through scripts/gen-contract.sh",
            file=sys.stderr,
        )
        return 2
    target_path = Path(argv[1])
    source = target_path.read_text()
    tree = ast.parse(source)
    owners = [
        Owner(path.stem, top_level_names(ast.parse(path.read_text())))
        for path in map(Path, argv[2:])
    ]

    shared: dict[str, list[str]] = {}
    kept: list[str] = []
    for node in tree.body:
        if isinstance(node, (ast.Import, ast.ImportFrom)):
            kept.append(ast.get_source_segment(source, node) or "")
            continue
        name = next(
            iter(top_level_names(ast.Module(body=[node], type_ignores=[]))), None
        )
        owner_module = None
        for owner in owners:
            if name is not None and name in owner.defined:
                if ast.dump(owner.defined[name]) != ast.dump(node):
                    print(
                        f"{target_path.name}: generated `{name}` differs from {owner.module}.py's; "
                        "the schemas restate one Rust type differently — check the schemars "
                        "settings each `skilltest schema` target uses, then run just gen-contract",
                        file=sys.stderr,
                    )
                    return 1
                owner_module = owner.module
                break
        if owner_module is not None and name is not None:
            shared.setdefault(owner_module, []).append(name)
        else:
            kept.append(ast.get_source_segment(source, node) or "")

    imports = [
        f"from .{module} import {', '.join(sorted(names))}"
        for module, names in sorted(shared.items())
    ]
    header = source[: source.index("from __future__")]
    body = "\n\n\n".join(kept[:1] + imports + kept[1:])
    target_path.write_text(header + body + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
