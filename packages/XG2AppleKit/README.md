# XG2AppleKit

MachVeil shared Apple platform package connecting `xg2_apple_bridge.h`, `WristStickKit`, and `DuoDeckKit`.

## Components

- **`XG2AppleBridgeC` & `XG2Models`**: Zero-copy C ABI bridge and typed Swift representations (`XG2BikeTheme`, `XG2WeaponType`, `XG2LiveTelemetry`, `MockXG2Bridge`).
- **`Mach1HapticsEngine`**: Deterministic subsonic turbine ramp (`0.15 -> 0.85`), peak `1.0` Mach-1 Sonic Shockwave at ~750 MPH, immediate `0.0` supersonic frictionless silence, and live `CoreHaptics` driver.
- **`XG2GhostCodec`**: Planar Delta/XOR + zero-run RLE + Deflate (`COMPRESSION_ZLIB`) + IEEE CRC-32 encoder/decoder for `xg2://ghost/v1?...` URLs.
- **`CyberBikeCockpitView`**: Low-text neon vector SwiftUI cockpit dashboard with 8-slot weapon bay, Super Nitro thruster, Mach-1 reactor arc, 2D radar, and rear-view mirror viewport slot.
