"""One product name everywhere a person can read it.

Each platform has one constant (two Swift ones, the cockpit app's Swift one and the TypeScript one),
and a few files that cannot import a constant repeat the word. The suites of each platform check
their own plists and pages. This checks that the platforms agree with each other and with the
scripts and the public pages.
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

CONSTANTS = {
    "antigravity-hud/src/ProductName.swift": r'static let display = "([^"]+)"',
    "antigravity-watch/Shared/Logic/ProductName.swift": r'static let display = "([^"]+)"',
    "agent-pod/apps/desktop/Sources/Core/ProductName.swift": r'static let display = "([^"]+)"',
    "agent-pod/packages/protocol/src/index.ts": r"export const PRODUCT_NAME = '([^']+)'",
}

LITERALS = {
    "antigravity-watch/build_shortcut.py": r'^PRODUCT_NAME = "([^"]+)"',
    "scripts/install.sh": r'^PRODUCT_NAME="([^"]+)"',
    "scripts/agy-phone-install.sh": r'^PRODUCT_NAME="([^"]+)"',
    "scripts/agy-release.sh": r'^PRODUCT_NAME="([^"]+)"',
    "README.md": r"<h1>(\w+)</h1>",
    "site/index.html": r"<title>(\w+)",
}


def found(path: str, pattern: str) -> str:
    match = re.search(pattern, (ROOT / path).read_text(encoding="utf-8"), re.MULTILINE)
    return match.group(1) if match else "not found"


class ProductNameTests(unittest.TestCase):
    def test_every_platform_uses_the_same_name(self) -> None:
        names = {path: found(path, pattern) for path, pattern in CONSTANTS.items()}
        self.assertEqual(len(set(names.values())), 1, names)
        self.assertNotIn("not found", names.values())

    def test_scripts_and_public_pages_repeat_it(self) -> None:
        name = found(*next(iter(CONSTANTS.items())))
        for path, pattern in LITERALS.items():
            with self.subTest(path=path):
                self.assertEqual(found(path, pattern), name)


if __name__ == "__main__":
    unittest.main()
