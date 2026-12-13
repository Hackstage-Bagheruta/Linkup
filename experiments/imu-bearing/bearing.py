"""Simulation model. No application entry point imports this module."""

from dataclasses import dataclass
from math import atan2, cos, degrees, hypot, isfinite, radians, sin
from typing import Literal

Vector = tuple[float, float, float]
Quaternion = tuple[float, float, float, float]  # scalar-first; active body-to-reference rotation
MAX_ANCHOR_AGE = 0.250
MAX_ATTITUDE_STEP = 0.065
MAX_ANCHOR_SKEW = 0.020
MIN_PLANAR_FRACTION = 0.20


@dataclass(frozen=True)
class DisplayBearing:
    degrees_clockwise: float | None
    status: Literal["measured", "estimated", "ble"]


BLE = DisplayBearing(None, "ble")


def product(a: Quaternion, b: Quaternion) -> Quaternion:
    w, x, y, z = a
    v, i, j, k = b
    return (w*v-x*i-y*j-z*k, w*i+x*v+y*k-z*j,
            w*j-x*k+y*v+z*i, w*k+x*j-y*i+z*v)


def conjugate(q: Quaternion) -> Quaternion:
    w, x, y, z = q
    return w, -x, -y, -z


def rotate(q: Quaternion, direction: Vector) -> Vector:
    _, x, y, z = product(product(q, (0.0, *direction)), conjugate(q))
    return x, y, z


def axis_angle(axis: Vector, angle_degrees: float) -> Quaternion:
    half = radians(angle_degrees) / 2
    length = hypot(*axis)
    return (cos(half), *(component * sin(half) / length for component in axis))


class BearingHold:
    """One selected peer per instance. Reset on peer change or end of ranging."""

    def __init__(self, *, enabled: bool = False):
        self.enabled = enabled
        self.reset()

    def reset(self):
        self.attitude: tuple[float, Quaternion] | None = None
        self.anchor: tuple[float, Vector] | None = None

    def update_attitude(self, timestamp: float, body_to_reference: Quaternion, *, usable: bool):
        length = hypot(*body_to_reference)
        if not usable or not isfinite(timestamp) or not isfinite(length) or length < 1e-8:
            self.reset()
            return
        if self.attitude:
            gap = timestamp - self.attitude[0]
            if gap <= 0 or gap > MAX_ATTITUDE_STEP:
                self.anchor = None
        self.attitude = timestamp, tuple(v / length for v in body_to_reference)

    def update_anchor(self, timestamp: float, body_direction: Vector | None, *, usable: bool):
        """Pass None on explicit direction loss, even when UWB distance remains valid."""
        if (not self.enabled or not usable or body_direction is None or
                not isfinite(timestamp) or self.attitude is None or
                abs(timestamp - self.attitude[0]) > MAX_ANCHOR_SKEW or
                (self.anchor is not None and timestamp <= self.anchor[0])):
            self.anchor = None
            return
        length = hypot(*body_direction)
        if not isfinite(length) or length < 1e-8:
            self.anchor = None
            return
        direction = tuple(v / length for v in body_direction)
        self.anchor = timestamp, rotate(self.attitude[1], direction)

    def display(self, now: float, *, screen_top_body_degrees: int = 0) -> DisplayBearing:
        """Body axes are x right, y toward portrait top, z out of screen.

        screen_top_body_degrees is the current screen-top axis in the body plane,
        clockwise from portrait top. UI owns sampling and expiry ticks.
        """
        if not self.enabled or self.anchor is None or self.attitude is None:
            return BLE
        anchor_time, reference_direction = self.anchor
        imu_time, body_to_reference = self.attitude
        if (not isfinite(now) or not 0 <= now - anchor_time < MAX_ANCHOR_AGE or
                not 0 <= now - imu_time <= MAX_ATTITUDE_STEP):
            self.anchor = None
            return BLE
        x, y, _ = rotate(conjugate(body_to_reference), reference_direction)
        if hypot(x, y) < MIN_PLANAR_FRACTION:
            return BLE
        bearing = (degrees(atan2(x, y)) - screen_top_body_degrees) % 360
        return DisplayBearing(bearing, "measured" if now == anchor_time else "estimated")
