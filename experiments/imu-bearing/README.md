# Short UWB bearing hold with device rotation

AgentBus task `bb07155d`. Run from the repository root with Python 3.10+ and the standard library:

```sh
python3 -B -m unittest discover -s experiments/imu-bearing -v
```

Try this only as a **display-only estimate** after verified native UWB ranging is available. The isolated simulator defaults off and imports no app code. With the direction anchored to a fixed target, a 35° phone rotation produces the expected 35° display correction. A synthetic gyro yaw bias of 12°/s adds 2.4° of error after 200 ms, even with no true rotation. A moving target can create much larger error without any sensor fault. One test moves the peer 30° while the phone stays fixed. The estimate stays at 0° until the next UWB measurement. These are deterministic examples rather than accuracy or latency measurements from real phones.

## Model and display contract

Normalize the platform sample to the portrait body frame with x right, y toward the top edge, and z out of the screen. Convert the trusted, time-aligned UWB unit direction into an arbitrary reference frame using the attitude at the anchor. Rotate it back into the current body frame with the inverse attitude, project onto the display plane, and subtract the clockwise offset of the current screen-top axis. The hold assumes the line of sight stays fixed in the reference frame for this brief interval. Phone translation, peer movement, reflections, and sensor drift can violate that assumption.

The simulation uses a 250 ms maximum hold, 65 ms maximum attitude gap, 20 ms anchor/attitude skew, and a minimum 0.20 display-plane projection. These are prototype thresholds to investigate with traces. A stationary sensor stream older than the attitude window also falls back. Session loss, explicit absence of direction, invalid sensor input, clock discontinuity, and loss of the selected friend clear the anchor. Update visible state on a display tick or expiry timer even if callbacks stop. Keep the arrow visually marked **Estimated** between valid UWB measurements. At expiry hide the arrow and use the existing BLE proximity signal. If the interface exposes a last observation, mark it **Stale** and keep it separate from current direction. No sample yields position, distance, compass heading, or map coordinates.

## Platform differences

- **iOS:** Evaluate Core Motion `CMMotionManager` with `xArbitraryZVertical` for relative attitude and Nearby Interaction's optional direction vector. Normalize quaternion direction and component order and confirm timestamp alignment. If the NI callback has no reliable measurement timestamp, bound measured callback latency in device traces or disable hold for that source. Handle display rotation separately from the Core Motion frame. [Core Motion device motion](https://developer.apple.com/documentation/coremotion/cmdevicemotion)
- **Android:** Evaluate `TYPE_GAME_ROTATION_VECTOR` using monotonic `SensorEvent.timestamp` and Jetpack UWB elapsed realtime. The relative rotation sensor avoids magnetic-north corrections but still drifts. Validate native UWB azimuth sign, axis and elevation support on each handset. If only azimuth is available, a full three-dimensional vector is unknown. Use a separately validated yaw-only path for a level handset, or suppress the estimate when tilt is significant. [Android position sensors](https://developer.android.com/develop/sensors-and-location/sensors/sensors_position) · [Android UWB guide](https://developer.android.com/develop/connectivity/uwb)
- **Both:** Test the phone's physical camera/screen orientation and the sensor reference conversion with a fixed target first. Preserve existing compass behavior and stop motion updates when the foreground precision session ends. Inspect gaps, drift, and timestamps rather than assuming a calibration status guarantees reliable direction.

## Physical validation before trying in Radar

| Setup | Verify |
| --- | --- |
| UWB iPhone 15 and iPhone 16 on recorded iOS 18+ builds | Compare fixed-target NI-only and NI plus relative attitude while turning 35° and 90°, rotating the display in both landscape modes, then pitching and rolling. Verify handedness with a known target left and right. |
| UWB-capable Pixel 8 Pro on Android 14 and Pixel 9 Pro on Android 15, with usable UWB angles confirmed at runtime | Repeat fixed-target test. Sample sensor and UWB timestamps together and verify behavior when elevation or all directional data is unavailable. |
| Fixed phone with moving peer, walking phone with fixed peer, and obstructed line of sight on both platforms | Compare hold against subsequent valid anchors, including error from translation. Check expiry and explicit direction loss even if distance remains valid. |
| Non-UWB or sensor-limited phone, simulated callbacks paused, and foreground session stopped on both platforms | Check ordinary BLE behavior, no persistent precise arrow, no delayed stale arrow on resume, and reanchoring only from fresh authenticated UWB. |
| Magnetic interference and busy RF environment | Relative attitude should avoid heading corrections. Record visible estimate coverage, frame jitter, and median and 95th-percentile angular error and age against ground truth before proposing a rollout. |

No phone or sensor streams were used for this experiment. Keep the prototype outside the app until a device experiment demonstrates reduced jitter without misleading direction during held samples.
