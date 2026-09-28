import copy
import tempfile
import unittest
from pathlib import Path

import record_rehearsal_release as release
from build_v36_rehearsal_package import RUNTIME_COPIES, canonical


class ReleaseRecordTests(unittest.TestCase):
    def test_historical_evidence_never_binds_to_new_source(self):
        evidence = [{"result": "passed", "sourceInputHash": "old", "showHash": "show"}]
        old = copy.deepcopy(evidence)
        self.assertFalse(release.bound_evidence(evidence, "new", "show")[0]["appliesToCurrentInputs"])
        self.assertTrue(release.bound_evidence(evidence, "old", "show")[0]["appliesToCurrentInputs"])
        self.assertFalse(release.bound_evidence([{"result": "passed"}], "new", "show")[0]["appliesToCurrentInputs"])
        self.assertEqual(evidence, old)

    def test_recorder_rejects_changed_or_mismatched_runtime(self):
        recipe, package = release.verified_package()
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            target = root / recipe.relative_to(release.ROOT)
            target.parent.mkdir(parents=True)
            target.write_bytes(recipe.read_bytes())
            profiles = release.ROOT / "Show-Control/Show-Profiles/show_profiles.json"
            copy_profiles = root / profiles.relative_to(release.ROOT)
            copy_profiles.parent.mkdir(parents=True)
            copy_profiles.write_bytes(profiles.read_bytes())
            for directory in RUNTIME_COPIES:
                (root / directory).mkdir(parents=True)
                (root / directory / "event_recipes.json").write_bytes(recipe.read_bytes())
                (root / directory / "show_profiles.json").write_bytes(profiles.read_bytes())
            release.verified_package(root)
            other = root / RUNTIME_COPIES[0] / "event_recipes.json"
            other.write_bytes(b"{}")
            with self.assertRaisesRegex(ValueError, "Runtime recipe drift"):
                release.verified_package(root)
            other.write_bytes(recipe.read_bytes())
            bad = dict(package, runtimeReady=True)
            target.write_bytes(canonical(bad) + b"\n")
            with self.assertRaisesRegex(ValueError, "identity"):
                release.verified_package(root)

    def test_mac_version_is_read_from_app_configurations(self):
        self.assertEqual(release.mac_version(), "1.1.0+17")


if __name__ == "__main__":
    unittest.main()
