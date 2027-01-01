"""Select Linux checks from a GitHub event. Run everything on uncertain input."""

import json
import os
import re
import subprocess
from pathlib import Path

# Production dependencies plus integration tests that cross package boundaries.
# Keep test-only edges separate so they do not propagate to library consumers.
DEPENDENCIES = {
    "atproto": set(),
    "credentials": set(),
    "oauth": {"atproto"},
    "worlds": set(),
    "realtime": {"worlds"},
    "core": {"atproto", "realtime"},
    "animation": {"core", "realtime"},
    "publishing": {"atproto"},
    "publisher_cli": {"atproto", "credentials", "oauth", "publishing", "worlds"},
    "operator_cli": {"credentials", "oauth", "publishing"},
    "appview": {"oauth", "publishing", "worlds"},
    "game_cdn": {"core", "publishing"},
    "docs": {"core", "publishing"},
    "npm": {"animation", "core", "realtime"},
    "multiplayer_runtime": {"publishing", "realtime", "appview", "core", "animation"},
}
ALL = set(DEPENDENCIES)
ROOTS = {
    **{
        f"packages/devolve_{key}/": key
        for key in (
            "atproto",
            "credentials",
            "oauth",
            "worlds",
            "realtime",
            "core",
            "animation",
            "publishing",
        )
    },
    **{
        f"apps/{key}/": key
        for key in ("publisher_cli", "operator_cli", "appview", "game_cdn")
    },
    "docs/": "docs",
    "apps/multiplayer_runtime/": "multiplayer_runtime",
    "packages/physics_react3d/": "multiplayer_runtime",
    "packages/devolve_wasm_abi/": "multiplayer_runtime",
    "packages/devolve_typescript_sdk_generator/": "npm",
    "tool/integration/": "npm",
}


def select(paths):
    checks = set()
    for path in paths:
        if path.endswith(
            (
                ".lock",
                "/pubspec.yaml",
                "/Cargo.toml",
                "/package.json",
                "/package-lock.json",
            )
        ):
            return ALL
        match = next(
            (key for root, key in ROOTS.items() if path.startswith(root)), None
        )
        if not match:
            return ALL
        checks.add(match)
    if not checks:
        return ALL
    while True:
        consumers = {key for key, deps in DEPENDENCIES.items() if deps & checks}
        if consumers <= checks:
            break
        checks.update(consumers)
    if "publisher_cli" in checks:
        checks.add("publishing")
    # Core and AppView have reciprocal dev dependencies.
    if checks & {"appview", "core"}:
        checks.update({"appview", "core"})
    return checks


def event_checks(event, ref, payload):
    if event == "pull_request":
        pr = payload["pull_request"]
        base, head, separator = pr["base"]["sha"], pr["head"]["sha"], "..."
    elif event == "push" and ref.startswith("refs/heads/"):
        base, head, separator = payload["before"], payload["after"], ".."
    else:
        return ALL
    if not all(
        re.fullmatch("[0-9a-f]{40}", sha) and sha != "0" * 40 for sha in (base, head)
    ):
        return ALL
    try:
        diff = subprocess.check_output(
            [
                "git",
                "diff",
                "--name-only",
                "--no-renames",
                "-z",
                base + separator + head,
            ]
        )
    except subprocess.CalledProcessError:
        return ALL
    return select(os.fsdecode(path) for path in diff.split(b"\0") if path)


if __name__ == "__main__":
    checks = event_checks(
        os.environ["GITHUB_EVENT_NAME"],
        os.environ["GITHUB_REF"],
        json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text()),
    )
    print("checks=" + json.dumps(sorted(checks)))
    print("build=" + str(bool(checks - {"npm", "multiplayer_runtime"})).lower())
