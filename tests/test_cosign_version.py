"""Every cosign the workflows install is an explicitly chosen release."""

import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent


class CosignVersionTests(unittest.TestCase):
    def test_every_install_names_a_release(self):
        # Without cosign-release the installer uses its own default, which lags
        # behind cosign's security releases. The steps may differ for a while:
        # Renovate updates registry-actions.yml in a pull request of its own.
        steps = 0
        for path in sorted((ROOT / ".github/workflows").glob("*.y*ml")):
            for job_id, job in yaml.safe_load(path.read_text())["jobs"].items():
                for step in job.get("steps", []):
                    if step.get("uses", "").startswith("sigstore/cosign-installer@"):
                        steps += 1
                        with self.subTest(workflow=path.name, job=job_id):
                            version = (step.get("with") or {}).get("cosign-release")
                            self.assertRegex(str(version), r"^v\d+\.\d+\.\d+$")
        self.assertGreater(steps, 0, "no cosign-installer step found")


if __name__ == "__main__":
    unittest.main()
