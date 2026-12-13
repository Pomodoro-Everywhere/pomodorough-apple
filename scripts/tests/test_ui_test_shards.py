from __future__ import annotations

import sys
import unittest
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parents[1]
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import ui_test_shards


class UITestShardsTests(unittest.TestCase):
    def test_every_ui_test_method_is_covered_exactly_once_across_shards(self) -> None:
        classes = ui_test_shards.discover_test_classes()
        self.assertGreaterEqual(len(classes), 10)
        expected = sorted(
            f"{cls}/{method}" for cls, methods in classes.items() for method in methods
        )
        for total in (3, 4, 5, 8, 16):
            with self.subTest(total=total):
                shards = ui_test_shards.plan_shards(total)
                self.assertEqual(len(shards), total)
                self.assertTrue(all(shards), "every shard must be non-empty")

                covered_methods: list[str] = []
                for bucket in shards:
                    for item in bucket:
                        self.assertTrue(item.startswith(f"{ui_test_shards.TARGET}/"))
                        parts = item.split("/")
                        if len(parts) == 2:
                            cls = parts[1]
                            covered_methods.extend(f"{cls}/{m}" for m in classes[cls])
                        elif len(parts) == 3:
                            covered_methods.append(f"{parts[1]}/{parts[2]}")
                        else:
                            self.fail(f"unexpected shard identifier: {item}")

                self.assertEqual(sorted(covered_methods), expected)

    def test_shards_are_deterministic_and_balanced(self) -> None:
        for total in (3, 4, 5, 8, 16):
            with self.subTest(total=total):
                first = ui_test_shards.plan_shards(total)
                second = ui_test_shards.plan_shards(total)
                self.assertEqual(first, second)
                self.assertTrue(all(len(bucket) >= 1 for bucket in first))

    def test_ax5_methods_cluster_into_fewer_shards_for_warm_reuse(self) -> None:
        shards = ui_test_shards.plan_shards(4)
        ax5_shards = [
            idx
            for idx, bucket in enumerate(shards)
            if any(ui_test_shards.launch_group(item) == "ax5" for item in bucket)
        ]
        self.assertLessEqual(
            len(ax5_shards),
            2,
            f"AccessibilityXXXL tests should cluster into <=2 of 4 shards, got {ax5_shards}",
        )


if __name__ == "__main__":
    unittest.main()
