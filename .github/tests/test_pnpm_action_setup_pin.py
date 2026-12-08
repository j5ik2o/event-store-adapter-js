import re
import tempfile
import unittest
from pathlib import Path

import yaml


WORKFLOWS_DIR = Path(__file__).resolve().parents[1] / "workflows"
ACTION_NAME = "pnpm/action-setup"
ACTION_PREFIX = f"{ACTION_NAME}@"
VULNERABLE_BOOTSTRAP_SHA = "0e279bb959325dab635dd2c09392533439d90093"
SAFE_EXAMPLE_SHA = "73e46992e05b19abd31f2f3c20e0e7370d762115"
SHA40_PATTERN = re.compile(r"^[0-9a-f]{40}$")


def collect_pnpm_action_setup_refs(
    workflows_dir: Path = WORKFLOWS_DIR,
) -> list[tuple[str, str]]:
    refs: list[tuple[str, str]] = []
    for path in sorted(workflows_dir.glob("*.y*ml")):
        doc = yaml.safe_load(path.read_text(encoding="utf-8"))
        if not isinstance(doc, dict):
            continue
        jobs = doc.get("jobs")
        if not isinstance(jobs, dict):
            continue
        for job_def in jobs.values():
            if not isinstance(job_def, dict):
                continue
            steps = job_def.get("steps")
            if not isinstance(steps, list):
                continue
            for step in steps:
                if not isinstance(step, dict):
                    continue
                uses = step.get("uses")
                if not isinstance(uses, str):
                    continue
                if uses == ACTION_NAME:
                    refs.append((path.name, ""))
                elif uses.startswith(ACTION_PREFIX):
                    refs.append((path.name, uses[len(ACTION_PREFIX):]))
    return refs


class PnpmActionSetupPinTest(unittest.TestCase):
    def assert_valid_pnpm_action_setup_refs(
        self,
        refs: list[tuple[str, str]],
    ) -> None:
        self.assertGreater(len(refs), 0, "pnpm/action-setup references must exist")

        for filename, ref in refs:
            self.assertRegex(
                ref,
                SHA40_PATTERN,
                f"{filename} must pin pnpm/action-setup to a 40-char commit SHA",
            )
            self.assertNotEqual(
                ref,
                VULNERABLE_BOOTSTRAP_SHA,
                f"{filename} must not use vulnerable pnpm/action-setup bootstrap SHA",
            )

        unique_refs = {ref for _, ref in refs}
        self.assertEqual(
            len(unique_refs),
            1,
            f"all workflows must share one pnpm/action-setup SHA, found: {sorted(unique_refs)}",
        )

    def test_all_pnpm_action_setup_refs_are_unified_safe_sha_pins(self) -> None:
        refs = collect_pnpm_action_setup_refs()
        self.assert_valid_pnpm_action_setup_refs(refs)

    def test_rejects_quoted_tag_reference(self) -> None:
        for uses_value in ('"pnpm/action-setup@v6"', "'pnpm/action-setup@v6'"):
            with self.subTest(uses=uses_value):
                with tempfile.TemporaryDirectory() as tmp:
                    tmp_dir = Path(tmp)
                    (tmp_dir / "ci.yml").write_text(
                        "jobs:\n"
                        "  build:\n"
                        "    steps:\n"
                        f"      - uses: pnpm/action-setup@{SAFE_EXAMPLE_SHA}\n"
                        f"      - uses: {uses_value}\n",
                        encoding="utf-8",
                    )
                    refs = collect_pnpm_action_setup_refs(tmp_dir)
                    self.assertEqual(len(refs), 2)
                    with self.assertRaisesRegex(AssertionError, "40-char commit SHA"):
                        self.assert_valid_pnpm_action_setup_refs(refs)

    def test_rejects_quoted_vulnerable_sha_reference(self) -> None:
        for uses_value in (
            f'"pnpm/action-setup@{VULNERABLE_BOOTSTRAP_SHA}"',
            f"'pnpm/action-setup@{VULNERABLE_BOOTSTRAP_SHA}'",
        ):
            with self.subTest(uses=uses_value):
                with tempfile.TemporaryDirectory() as tmp:
                    tmp_dir = Path(tmp)
                    (tmp_dir / "ci.yml").write_text(
                        "jobs:\n"
                        "  build:\n"
                        "    steps:\n"
                        f"      - uses: pnpm/action-setup@{SAFE_EXAMPLE_SHA}\n"
                        f"      - uses: {uses_value}\n",
                        encoding="utf-8",
                    )
                    refs = collect_pnpm_action_setup_refs(tmp_dir)
                    self.assertEqual(len(refs), 2)
                    with self.assertRaisesRegex(
                        AssertionError,
                        "vulnerable pnpm/action-setup bootstrap SHA",
                    ):
                        self.assert_valid_pnpm_action_setup_refs(refs)

    def test_rejects_mismatched_sha_pins_across_workflows(self) -> None:
        other_sha = "1111111111111111111111111111111111111111"
        with tempfile.TemporaryDirectory() as tmp:
            tmp_dir = Path(tmp)
            (tmp_dir / "ci.yml").write_text(
                "jobs:\n"
                "  build:\n"
                "    steps:\n"
                f"      - uses: pnpm/action-setup@{SAFE_EXAMPLE_SHA}\n",
                encoding="utf-8",
            )
            (tmp_dir / "release.yml").write_text(
                "jobs:\n"
                "  publish:\n"
                "    steps:\n"
                f"      - uses: pnpm/action-setup@{other_sha}\n",
                encoding="utf-8",
            )
            refs = collect_pnpm_action_setup_refs(tmp_dir)
            self.assertEqual(len(refs), 2)
            with self.assertRaisesRegex(
                AssertionError,
                "all workflows must share one pnpm/action-setup SHA",
            ):
                self.assert_valid_pnpm_action_setup_refs(refs)


if __name__ == "__main__":
    unittest.main()
