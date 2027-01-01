import re
import subprocess
import unittest
from pathlib import Path
from unittest.mock import patch

from ci_changes import ALL, ROOTS, event_checks, select

BASE = "a" * 40
HEAD = "b" * 40


class SelectionTests(unittest.TestCase):
    def test_focused_checks(self):
        for path, expected in [
            ("docs/content/api.md", {"docs"}),
            ("apps/publisher_cli/bin/devolve.dart", {"publisher_cli", "publishing"}),
            ("apps/multiplayer_runtime/lib/host.dart", {"multiplayer_runtime"}),
            ("packages/devolve_wasm_abi/abi.rs", {"multiplayer_runtime"}),
            ("packages/devolve_typescript_sdk_generator/lib/api.dart", {"npm"}),
            (
                "packages/devolve_animation/lib/src/clip.dart",
                {"animation", "npm", "multiplayer_runtime"},
            ),
            (
                "packages/devolve_credentials/lib/store.dart",
                {"credentials", "operator_cli", "publisher_cli", "publishing"},
            ),
        ]:
            with self.subTest(path=path):
                self.assertEqual(select([path]), expected)

    def test_transitive_consumers(self):
        self.assertTrue(
            {
                "worlds",
                "realtime",
                "core",
                "animation",
                "game_cdn",
                "docs",
                "appview",
                "npm",
                "multiplayer_runtime",
            }
            <= select(["packages/devolve_worlds/lib/id.dart"])
        )
        self.assertIn("multiplayer_runtime", select(["apps/appview/lib/hub.dart"]))

    def test_local_dependencies_include_consumers(self):
        repo = Path(__file__).resolve().parents[2]
        roots = {(repo / root).resolve(): check for root, check in ROOTS.items()}
        for spec in [
            *repo.glob("apps/*/pubspec.yaml"),
            *repo.glob("packages/*/pubspec.yaml"),
            repo / "docs/pubspec.yaml",
        ]:
            consumer = roots[spec.parent]
            for path in re.findall(r"^ +path: (\.\./\S+)", spec.read_text(), re.M):
                dep = (spec.parent / path).resolve().relative_to(repo)
                self.assertIn(consumer, select([f"{dep}/lib/change.dart"]), str(spec))

    def test_full_fallback(self):
        for paths in (
            [],
            ["unknown"],
            ["docs/a", "tool/new.dart"],
            ["docs/pubspec.yaml"],
            ["apps/multiplayer_runtime/wasm_host/Cargo.lock"],
        ):
            self.assertEqual(select(paths), ALL)
        self.assertEqual(
            event_checks("workflow_dispatch", "refs/heads/master", {}), ALL
        )
        self.assertEqual(event_checks("push", "refs/tags/v1", {}), ALL)
        self.assertEqual(
            event_checks("push", "refs/heads/new", {"before": "0" * 40, "after": HEAD}),
            ALL,
        )

    @patch("ci_changes.subprocess.check_output")
    def test_push_and_pr_ranges_include_both_sides_of_moves(self, diff):
        diff.return_value = b"docs/old name\0packages/devolve_wasm_abi/new\0"
        push = {"before": BASE, "after": HEAD}
        pr = {"pull_request": {"base": {"sha": BASE}, "head": {"sha": HEAD}}}
        for event, payload, separator in [
            ("push", push, ".."),
            ("pull_request", pr, "..."),
        ]:
            self.assertEqual(
                event_checks(event, "refs/heads/topic", payload),
                {"docs", "multiplayer_runtime"},
            )
            args = diff.call_args.args[0]
            self.assertIn("--no-renames", args)
            self.assertEqual(args[-1], BASE + separator + HEAD)
        diff.side_effect = subprocess.CalledProcessError(128, "git")
        self.assertEqual(event_checks("push", "refs/heads/topic", push), ALL)
