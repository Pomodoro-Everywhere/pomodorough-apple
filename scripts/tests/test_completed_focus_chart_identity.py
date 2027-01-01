"""Headless source-wiring pins for Mountains landscape and accessible list."""
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
SCREEN = ROOT / "Sources/Views/MountainsScreen.swift"
RIDGE = ROOT / "Sources/Views/MountainsRidgeView.swift"
CONTROLLER = ROOT / "Sources/MountainsController.swift"


class MountainsLandscapeWiringTests(unittest.TestCase):
    def test_ridge_draws_far_before_near_with_straight_lines_and_hides_canvas_from_voiceover(self):
        source = RIDGE.read_text(encoding="utf-8")
        far_pos = source.index("drawRidge(landscape.far,")
        near_pos = source.index("drawRidge(landscape.near,")
        self.assertLess(far_pos, near_pos)
        self.assertIn("path.addLine(to: point)", source)
        self.assertNotIn("addCurve(", source)
        self.assertNotIn("addQuadCurve(", source)
        self.assertIn(".accessibilityHidden(true)", source)

    def test_screen_pairs_ridge_with_accessible_list_and_sanitizes_estimated_starts(self):
        screen = SCREEN.read_text(encoding="utf-8")
        controller = CONTROLLER.read_text(encoding="utf-8")
        self.assertIn("MountainsRidgeView(", screen)
        self.assertIn("accessibleList(output: output, spans: spans)", screen)
        self.assertIn(".onKeyPress(.leftArrow)", screen)
        self.assertIn(".onKeyPress(.rightArrow)", screen)
        self.assertIn("knownStartedAt", screen)
        self.assertIn("sanitizeHistoryForLandscape(history)", controller)
        self.assertIn("calendar.dateInterval(of: .day, for: dayStart)?.end", controller)


if __name__ == "__main__":
    unittest.main()
