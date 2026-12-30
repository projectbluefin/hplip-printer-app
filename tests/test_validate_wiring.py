#!/usr/bin/env python3
"""Tests run by a path-filtered workflow must also run from `just validate`.

Those workflows do not run in the merge queue or before publishing;
`just verify` does, and it starts with `just validate`.
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ("hp-discovery", "hp-plugin-state", "plugin-arch",
             "plugin-download-bounds")
SCRIPT = re.compile(r"^\s*(?:run:\s*)?(?:sh\s+)?(tests/[\w-]+\.sh)\s*$", re.M)


class ValidateWiring(unittest.TestCase):
    def test_workflow_tests_run_from_validate(self):
        justfile = (ROOT / "Justfile").read_text()
        recipe = re.search(r"^validate:\n((?:    .*\n)+)", justfile, re.M).group(1)
        wired = set(SCRIPT.findall(recipe))
        for name in WORKFLOWS:
            with self.subTest(workflow=name):
                workflow = ROOT / ".github/workflows" / f"{name}.yml"
                scripts = set(SCRIPT.findall(workflow.read_text()))
                self.assertTrue(scripts, "no test script found")
                self.assertEqual(scripts - wired, set())


if __name__ == "__main__":
    unittest.main()
