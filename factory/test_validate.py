"""Exercise the OFS validator using isolated copies of the pilot fixture."""

import shutil
import subprocess
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory


FACTORY = Path(__file__).resolve().parent


class ValidateTest(unittest.TestCase):
    def setUp(self):
        temporary = TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        shutil.copy(FACTORY / "factory.yaml", self.root)
        for name in ("stages", "workers"):
            shutil.copytree(FACTORY / name, self.root / name)

    def run_validator(self):
        return subprocess.run(
            [sys.executable, str(FACTORY / "validate.py"), str(self.root)],
            capture_output=True,
            text=True,
            check=False,
        )

    def change(self, relative, previous, replacement):
        path = self.root / relative
        content = path.read_text(encoding="utf-8")
        self.assertIn(previous, content)
        path.write_text(content.replace(previous, replacement, 1), encoding="utf-8")

    def assert_invalid(self, reason):
        result = self.run_validator()
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn(reason, result.stderr)

    def test_valid_factory(self):
        result = self.run_validator()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_malformed_yaml(self):
        (self.root / "factory.yaml").write_text("blueprint: [", encoding="utf-8")
        self.assert_invalid("expected the node content")

    def test_duplicate_key(self):
        self.change("factory.yaml", 'schemaVersion: "0.1"', 'schemaVersion: "0.1"\nschemaVersion: "0.1"')
        self.assert_invalid("duplicate YAML key")

    def test_missing_reviewer(self):
        (self.root / "workers/reviewer/worker.md").unlink()
        self.assert_invalid("requires exactly one reviewer")

    def test_review_cannot_run_as_foreman(self):
        self.change("factory.yaml", "worker: reviewer", "worker: foreman")
        self.assert_invalid("review stage must use the independent reviewer")

    def test_missing_prompt(self):
        (self.root / "stages/review.md").unlink()
        self.assert_invalid("missing file: stages/review.md")

    def test_invalid_transition(self):
        self.change("factory.yaml", "to: end", "to: not-a-stage")
        self.assert_invalid("invalid transition")

    def test_unreachable_end(self):
        self.change("factory.yaml", "to: end", "to: handoff")
        self.assert_invalid("end is unreachable")

    def test_reserved_stage_name(self):
        self.change("factory.yaml", "    handoff:", "    end:")
        self.assert_invalid("should not be valid under")

    def test_bad_frontmatter(self):
        self.change("workers/reviewer/worker.md", "workerRole: review", "workerRole: bogus")
        self.assert_invalid("workerRole")
