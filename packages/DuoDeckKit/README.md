# DuoDeckKit

Foldable dual-pane game cockpit layout solver, simulator override controller, and UIKit/SwiftUI dual-viewport container tailored for foldable iOS devices and standard slab iPhones.

## Features

- **`DuoPosture` & `DuoLayoutSolver`**: Pure cross-platform geometry solver computing HUD-free 3D viewport frames, lower interactive cockpit deck bounds, crease margin avoidance, and 180°-rotated tabletop 2-player viewports.
- **`HingeSimulationController`**: Deterministic posture override via `DUODECK_SIM_POSTURE=clamshell@115`, launch arguments, programmatic API, or compact debug pill.
- **`DuoCockpitContainerView` & `DuoCockpitScene`**: Native UIKit/SwiftUI dual-pane host container with pluggable `DuoHardwarePostureProviding` sensor support and graceful single-pane fallback on slab iPhones.
