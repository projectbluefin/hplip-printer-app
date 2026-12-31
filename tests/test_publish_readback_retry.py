"""Retry the registry push and read-back only while GHCR does not know a new upload yet."""

import os
import stat
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
WORKFLOW = ROOT / ".github/workflows/registry-actions.yml"


def publish_script():
    steps = yaml.safe_load(WORKFLOW.read_text())["jobs"]["publish"]["steps"]
    return next(s["run"] for s in steps if s.get("id") == "image")


class PublishReadbackRetryTests(unittest.TestCase):
    def run_helper(self, failures, message, name="inspect_after_push", args="--raw docker://example"):
        script = publish_script()
        self.assertIn(f"{name}() {{", script)
        helper = script[script.index(f"{name}() {{"):]
        helper = helper[:helper.index("\n}\n") + 3]
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            (tmp / "count").write_text("0")
            fake = tmp / "skopeo"
            fake.write_text(textwrap.dedent("""\
                #!/usr/bin/env bash
                n=$(( $(cat "$DIR/count") + 1 )); echo "$n" > "$DIR/count"
                if [ "$n" -le "$FAILURES" ]; then echo "$MESSAGE" >&2; exit 1; fi
                echo '{"ok":true}'
                """))
            fake.chmod(fake.stat().st_mode | stat.S_IXUSR)
            result = subprocess.run(
                ["bash", "-c", f"set -euo pipefail\nsleep() {{ :; }}\nauthfile=auth.json\n{helper}\n{name} {args}"],
                env={**os.environ, "PATH": f"{tmp}:{os.environ['PATH']}", "DIR": str(tmp),
                     "FAILURES": str(failures), "MESSAGE": message},
                capture_output=True, text=True, check=False)
            return result, int((tmp / "count").read_text())

    def test_manifest_unknown_is_retried(self):
        result, calls = self.run_helper(2, "reading manifest: manifest unknown")
        self.assertEqual((result.returncode, calls), (0, 3), result.stderr)
        self.assertEqual(result.stdout.strip(), '{"ok":true}')

    def test_lasting_manifest_unknown_fails_after_four_attempts(self):
        result, calls = self.run_helper(99, "reading manifest: manifest unknown")
        self.assertEqual((result.returncode, calls), (1, 4))

    def test_any_other_error_fails_at_once(self):
        result, calls = self.run_helper(99, "unauthorized: authentication required")
        self.assertEqual((result.returncode, calls), (1, 1))

    def test_every_read_after_a_push_uses_the_helper(self):
        after_push = publish_script().split("sources=()", 1)[1]
        self.assertEqual(after_push.count("inspect_after_push "), 3)
        self.assertNotIn("skopeo inspect", after_push)

    def run_push(self, failures, message):
        return self.run_helper(failures, message, "push_layout", "oci:layout:build docker://example")

    def test_blob_unknown_push_is_retried(self):
        result, calls = self.run_push(2, "uploading manifest: blob unknown to registry")
        self.assertEqual((result.returncode, calls), (0, 3), result.stderr)

    def test_lasting_blob_unknown_push_fails_after_four_attempts(self):
        result, calls = self.run_push(99, "uploading manifest: blob unknown to registry")
        self.assertEqual((result.returncode, calls), (1, 4))
        self.assertIn("blob unknown", result.stderr)

    def test_any_other_push_error_fails_at_once(self):
        result, calls = self.run_push(99, "unauthorized: authentication required")
        self.assertEqual((result.returncode, calls), (1, 1))

    def test_the_image_push_uses_the_helper(self):
        after_helpers = publish_script().split("sources=()", 1)[1]
        self.assertEqual(after_helpers.count("push_layout "), 1)
        self.assertNotIn("skopeo copy", after_helpers)


if __name__ == "__main__":
    unittest.main()
