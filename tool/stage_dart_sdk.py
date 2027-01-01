"""Stage the public Dart SDK packages for pub.dev without editing the checkout."""

import argparse
import re
import shutil
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
PACKAGES = (
    "devolve_atproto",
    "devolve_worlds",
    "devolve_realtime",
    "devolve_core",
    "devolve_animation",
)
LOCAL_DEPENDENCY = re.compile(r"^  (\w+):\n    path: (\S+)$", re.MULTILINE)


def stage(destination: Path) -> None:
    sources = {name: ROOT / "packages" / name for name in PACKAGES}
    specs = {
        name: (source / "pubspec.yaml").read_text(encoding="utf-8")
        for name, source in sources.items()
    }
    versions = {
        name: re.search(r"^version: (\S+)$", spec, re.MULTILINE).group(1)
        for name, spec in specs.items()
    }

    def hosted(match: re.Match[str]) -> str:
        name, path = match.groups()
        if name == "devolve_node" and path == "../../apps/appview":
            # The AppView is used by checkout integration tests.
            return ""
        if name not in versions or path != f"../{name}":
            raise ValueError(f"Unexpected local dependency {name}: {path}")
        return f"  {name}: ^{versions[name]}"

    release_specs = {}
    for name, spec in specs.items():
        spec = re.sub(r"^publish_to: none\n", "", spec, flags=re.MULTILINE)
        spec = LOCAL_DEPENDENCY.sub(hosted, spec)
        if re.search(r"^\s*path:", spec, re.MULTILINE):
            raise ValueError(f"{name} still has a local dependency")
        if not re.search(r"^(homepage|repository):", spec, re.MULTILINE):
            spec = spec.replace(
                f"version: {versions[name]}\n",
                f"version: {versions[name]}\n"
                "homepage: https://github.com/devolve-gg/devolve_sdk\n",
                1,
            )
        release_specs[name] = spec

    destination.mkdir(parents=True, exist_ok=True)
    if any((destination / name).exists() for name in PACKAGES):
        raise FileExistsError("Choose a destination with no staged SDK packages.")
    for name, source in sources.items():
        package = destination / name
        shutil.copytree(source / "lib", package / "lib")
        (package / "pubspec.yaml").write_text(release_specs[name], encoding="utf-8")
        shutil.copyfile(ROOT / "LICENSE", package / "LICENSE")
        readme = source / "README.md"
        if readme.exists():
            shutil.copyfile(readme, package / readme.name)
        else:
            description = re.search(
                r"^description: (.+)$", specs[name], re.MULTILINE
            ).group(1)
            (package / "README.md").write_text(
                f"# {name}\n\n{description}\n", encoding="utf-8"
            )
        changelog = source / "CHANGELOG.md"
        if changelog.exists():
            shutil.copyfile(changelog, package / changelog.name)
        else:
            (package / "CHANGELOG.md").write_text(
                f"## {versions[name]}\n\nInitial public release.\n", encoding="utf-8"
            )
        print(package)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path)
    stage(parser.parse_args().destination.resolve())
