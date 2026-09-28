import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).with_name("validate_flutter_release_version.py")


class FrozenVersionTests(unittest.TestCase):
    def test_archive_validation_never_changes_version(self):
        with tempfile.TemporaryDirectory() as folder:
            spec, config = Path(folder) / "pubspec.yaml", Path(folder) / "Generated.xcconfig"
            spec.write_text("name: example\nversion: 1.1.0+14\n")
            for version, expected in (("14", 0), ("13", 1)):
                config.write_text(f"FLUTTER_BUILD_NAME=1.1.0\nFLUTTER_BUILD_NUMBER={version}\n")
                result = subprocess.run(["python3", str(SCRIPT), "--pubspec", str(spec), "--generated-xcconfig", str(config)], capture_output=True)
                self.assertEqual(result.returncode, expected, result.stderr.decode())
                self.assertEqual(spec.read_text(), "name: example\nversion: 1.1.0+14\n")


if __name__ == "__main__":
    unittest.main()
