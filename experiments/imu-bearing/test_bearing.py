import math
import unittest

from bearing import BLE, BearingHold, axis_angle


class BearingTests(unittest.TestCase):
    def setUp(self):
        self.hold = BearingHold(enabled=True)
        self.orient(0, 0)
        self.hold.update_anchor(0, (0, 1, 0), usable=True)

    def orient(self, t, degrees, *, usable=True, axis=(0, 0, 1)):
        self.hold.update_attitude(t, axis_angle(axis, degrees), usable=usable)

    def test_default_off_and_no_anchor(self):
        for hold in (BearingHold(), BearingHold(enabled=True)):
            hold.update_attitude(0, (1, 0, 0, 0), usable=True)
            self.assertEqual(BLE, hold.display(0))

    def test_rotation_and_screen_axes(self):
        self.assertEqual("measured", self.hold.display(0).status)
        self.orient(0.05, 35)
        self.assertAlmostEqual(35, self.hold.display(0.05).degrees_clockwise)
        for screen_top, expected in ((90, 305), (180, 215), (270, 125)):
            with self.subTest(screen_top=screen_top):
                reading = self.hold.display(0.05, screen_top_body_degrees=screen_top)
                self.assertEqual("estimated", reading.status)
                self.assertAlmostEqual(expected, reading.degrees_clockwise)

    def test_pitch_can_make_projection_unusable(self):
        self.orient(0.05, 90, axis=(1, 0, 0))
        self.assertEqual(BLE, self.hold.display(0.05))

    def test_bias_error_is_bounded_in_time_and_new_anchor_resets(self):
        for index in range(1, 6):
            t = index * 0.04
            self.orient(t, 12 * t)
        self.assertAlmostEqual(2.4, self.hold.display(0.20).degrees_clockwise)
        self.hold.update_anchor(0.20, (0, 1, 0), usable=True)
        self.assertAlmostEqual(0, self.hold.display(0.20).degrees_clockwise)
        for index in range(6, 12):
            self.orient(index * 0.04, 12 * index * 0.04)
        self.orient(0.451, 12 * 0.451)
        self.assertEqual(BLE, self.hold.display(0.451))

    def test_peer_motion_is_unobservable_until_a_new_measurement(self):
        # The device stays still while simulated truth moves 30 degrees.
        self.orient(0.05, 0)
        estimate = self.hold.display(0.05)
        self.assertEqual("estimated", estimate.status)
        self.assertAlmostEqual(0, estimate.degrees_clockwise)
        truth_radians = math.radians(30)
        self.hold.update_anchor(0.05, (math.sin(truth_radians), math.cos(truth_radians), 0), usable=True)
        measured = self.hold.display(0.05)
        self.assertEqual("measured", measured.status)
        self.assertAlmostEqual(30, measured.degrees_clockwise)

    def test_quality_loss_gap_and_direction_loss_clear_anchor(self):
        for invalidation in (
            lambda: self.orient(0.05, 0, usable=False),
            lambda: self.orient(0.07, 0),
            lambda: self.hold.update_anchor(0.05, None, usable=False),
            lambda: self.hold.update_attitude(0.05, (math.nan, 0, 0, 0), usable=True),
            self.hold.reset,
        ):
            self.setUp()
            invalidation()
            self.orient(0.08, 0)
            self.assertEqual(BLE, self.hold.display(0.08))

    def test_future_and_out_of_sync_inputs_fail_closed(self):
        self.hold.update_anchor(0.05, (0, 1, 0), usable=True)
        self.assertEqual(BLE, self.hold.display(0.05))
        self.orient(0.05, 0)
        self.hold.update_anchor(0.05, (0, 1, 0), usable=True)
        self.assertEqual(BLE, self.hold.display(0.04))


if __name__ == "__main__":
    unittest.main()
