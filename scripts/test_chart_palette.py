#!/usr/bin/env python3
"""Fail-capable tests for the Flowlight chart palette contract."""

from __future__ import annotations

import importlib.util
import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
MODULE_PATH = ROOT / "scripts/check_chart_palette.py"
SPEC = importlib.util.spec_from_file_location("check_chart_palette", MODULE_PATH)
assert SPEC and SPEC.loader
PALETTE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(PALETTE)
SOURCE = ROOT / "Flowlight/UI/DesignTokens.swift"


class ChartPaletteTests(unittest.TestCase):
    def setUp(self):
        source = SOURCE.read_text(encoding="utf-8")
        self.tokens = PALETTE.parse_tokens(source)
        self.replay_tint = PALETTE.parse_replay_tint(source)

    def test_committed_light_and_dark_palettes_pass(self):
        self.assertEqual(PALETTE.validate(self.tokens, self.replay_tint), [])

    def test_directional_collision_is_rejected_under_normal_and_cvd_vision(self):
        self.tokens["sent"] = dict(self.tokens["received"])
        issues = PALETTE.validate(self.tokens, self.replay_tint)
        joined = "\n".join(issues)
        self.assertIn("directional received/sent normal Delta E", joined)
        self.assertIn("directional received/sent protan Delta E", joined)
        self.assertIn("directional received/sent deutan Delta E", joined)

    def test_low_contrast_mark_is_rejected_in_both_modes(self):
        self.tokens["received"] = dict(self.tokens["surface"])
        issues = "\n".join(PALETTE.validate(self.tokens, self.replay_tint))
        self.assertIn("light received contrast", issues)
        self.assertIn("dark received contrast", issues)

    def test_missing_semantic_token_fails_closed(self):
        del self.tokens["graphInvocation"]
        self.assertEqual(PALETTE.validate(self.tokens, self.replay_tint), ["missing semantic token: graphInvocation"])

    def test_replay_non_adjacent_roles_cannot_collide(self):
        self.tokens["replayNamed"] = dict(self.tokens["replayUser"])
        issues = "\n".join(PALETTE.validate(self.tokens, self.replay_tint))
        self.assertIn("light replay replayUser/replayNamed normal Delta E", issues)
        self.assertIn("dark replay replayUser/replayNamed deutan Delta E", issues)

    def test_opaque_replay_tint_loses_contrast_despite_passing_base_palette(self):
        issues = "\n".join(PALETTE.validate(self.tokens, 0.7))
        self.assertIn("light Replay role mark on replayTool card (sRGB) contrast", issues)
        self.assertIn("dark Replay role mark on replayTool card (linear sRGB) contrast", issues)
        self.assertIn("dark Replay text on replayUser card (linear sRGB) contrast", issues)

    def test_missing_replay_tint_fails_closed(self):
        self.assertEqual(PALETTE.validate(self.tokens, None), ["replayCardTintOpacity must be a number between 0 and 1"])


if __name__ == "__main__":
    unittest.main()
