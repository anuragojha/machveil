# WristStickKit

Game-agnostic Apple Watch and iPhone viewing-plane motion steering, recoil-impulse gesture detection with 150 ms steer-lock clamping, and a 100 Hz 32-byte binary UDP link over `Network.framework`.

## Features

- **`MotionSample` & `MotionSampleSource`**: Value-type 9-axis motion sample (`g` linear user acceleration, `rad` attitude, `rad/s` rotation rate), deterministic CSV/JSON `RecordedMotionSource`, and live `CoreMotionSource` with `multiply(byInverseOf:)` zero-pose calibration.
- **`MotionSteeringFilter`**: Viewing-plane lateral tilt steering (`2.0°` deadzone, `18.0°` full lock) mapped to N64-compatible `Int8` `[-80, +80]` and normalized `[-1.0, +1.0]`, plus optional `>80%` lock auto-drift flags.
- **`RecoilImpulseDetector`**: Orthogonal recoil jerk detector with a `0.9g` 150 ms steer-lock clamp and `1.8g` positive-jerk trigger with `0.25s` rebound cooldown.
- **`WristLinkPacket` & `WristLinkTransport`**: Fixed 32-byte little-endian CRC-16 verified `ControlPacket` and `TelemetryPacket` over UDP (`_xg2wrist._udp` Bonjour or direct host/port).
