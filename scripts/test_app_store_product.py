#!/usr/bin/env python3
"""Exercise Store product gate fixtures without requiring Xcode or distribution credentials."""
from pathlib import Path
import re
import subprocess
import unittest

SCRIPT = Path(__file__).with_name("check_app_store_product.sh")


class StoreProductGateTests(unittest.TestCase):
    def test_accepts_valid_entitlements_and_identity(self):
        for fixture in (
            "valid-store-entitlements", "valid-ad-hoc-entitlements", "valid-distribution-entitlements",
            "valid-product-identity", "valid-build-override", "valid-filter-packaging",
        ):
            with self.subTest(fixture=fixture):
                result = subprocess.run([str(SCRIPT), "--self-test-" + fixture], capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_rejects_invalid_products_with_a_diagnostic(self):
        fixtures = set(re.findall(r"--self-test-[a-z-]+", SCRIPT.read_text()))
        for fixture in sorted(fixtures):
            if fixture.startswith("--self-test-valid-"):
                continue
            with self.subTest(fixture=fixture):
                result = subprocess.run([str(SCRIPT), fixture], capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0, fixture)
                self.assertIn("App Store product check failed:", result.stderr)
                self.assertNotIn("self-test was not rejected", result.stderr)


if __name__ == "__main__":
    unittest.main()
