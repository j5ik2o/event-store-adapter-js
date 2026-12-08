import re
import unittest
from pathlib import Path


WORKFLOWS_DIR = Path(__file__).resolve().parents[1] / "workflows"
VULNERABLE_BOOTSTRAP_SHA = "0e279bb959325dab635dd2c09392533439d90093"
USES_PATTERN = re.compile(
    r"^\s*(?:-\s*)?uses:\s*pnpm/action-setup@([^\s#]+)",
    re.MULTILINE,
)
SHA40_PATTERN = re.compile(r"^[0-9a-f]{40}$")


def collect_pnpm_action_setup_refs() -> list[tuple[str, str]]:
    refs: list[tuple[str, str]] = []
    for path in sorted(WORKFLOWS_DIR.glob("*.y*ml")):
        text = path.read_text(encoding="utf-8")
        for match in USES_PATTERN.finditer(text):
            refs.append((path.name, match.group(1)))
    return refs


class PnpmActionSetupPinTest(unittest.TestCase):
    def test_all_pnpm_action_setup_refs_are_unified_safe_sha_pins(self) -> None:
        refs = collect_pnpm_action_setup_refs()
        self.assertGreater(len(refs), 0, "pnpm/action-setup references must exist")

        for filename, ref in refs:
            with self.subTest(workflow=filename, ref=ref):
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


if __name__ == "__main__":
    unittest.main()
