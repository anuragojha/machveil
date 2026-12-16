# MachVeil

Unofficial native `arm64` Apple platform engineering suite—spanning **macOS** (`MachVeil.app`, Metal + EDR), **iOS & Foldable Dual-Pane Cockpit** (`MachVeilDuo.app`), **Apple Watch** (`MachVeilWatch.app` paired controller + standalone `320×240` ARM NEON software rasterizer), and four reusable MIT packages.

Based on **[`jrnelluc`](https://github.com/jrnelluc)**'s **[SkylineDrop (`jrnelluc/xg2-decomp`)](https://github.com/jrnelluc/xg2-decomp)** (`v1.0.3`)—the byte-matching decompilation and native Windows, Linux, and Steam Deck port—with deep gratitude to `jrnelluc` for the upstream decompilation, 64-bit `P32` architecture, and deterministic verification suite.

> **Unofficial & Non-Affiliated Project**
>
> **MachVeil** (`MachVeil.app`, `MachVeilDuo.app`, `MachVeilWatch.app`) is an unofficial, independent project by Anurag Ojha. It is **not** an official SkylineDrop release and is **not** affiliated with, endorsed by, tested by, or supported by **SkylineDrop** or **[`jrnelluc`](https://github.com/jrnelluc)**. Please do not report issues or request support for MachVeil builds from the upstream SkylineDrop project.

> **Bring-Your-Own-ROM (BYO-ROM) & Scope Notice**
>
> All code, Swift/LLVM packages, shaders, scripts, and portability patches distributed in this repository are licensed under the **MIT License** (see [`LICENSE`](LICENSE) and [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)), with all rights granted by MIT.
>
> This repository contains **zero** ROM images, extracted game media, screenshots, audio banks, or decompiled game translation units. Assembling and running a local game build requires bootstrapping the upstream engine (`./scripts/bootstrap_engine.sh`) and supplying your own legally obtained personal backup of the *Extreme-G 2* (USA) cartridge dump (`12,582,912` bytes, big-endian `.z64` `SHA-256: 0b5d9904cf45a92396396308506da0ae258afe44a902c96e50d0ff4969c67500`). The MIT license on this repository's code grants **no** rights to third-party game IP, trademarks, or ROM data; locally assembled game builds are for personal, non-commercial interoperability use only and are not intended for App Store or binary distribution.

---

## What's Built Today

- **macOS (`MachVeil.app`)**: Native Apple Silicon (`arm64`) Metal renderer with strict vanilla `jrnelluc/xg2-decomp` (`v1.0.3`) gameplay and rendering parity (upstream CRT Picture Style, scissored porthole depth clears, two-pass stencil decals, 120+ Hz ProMotion matrix interpolation, immutable signed `.app` bundle routing user data to `~/Library/Application Support/MachVeil`, `17/17` bit-exact deterministic replay parity with Windows/Linux, and zero extra desktop features or `input.cpp` hooks).
- **iOS & Foldable Dual-Pane Cockpit (`MachVeilDuo.app`)**: HUD-free panoramic top 3D windshield paired with a lower diegetic cyber-bike telemetry console, live `256×96` 3D rear-view mirror corridor camera, `180°` counter-rotated 2-player Tabletop Face-to-Face split-screen, **Mach-1 Sonic Boom → Supersonic Silence** `CoreHaptics` engine (`0–749 MPH` turbine ramp, peak `750 MPH` sonic shockwave, immediate `0.0` supersonic silence), and `<2.5 KB` (`~388-byte` single-lap) `xg2://ghost/v1` shareable Ghost Bike hologram challenges.
- **Apple Watch (`MachVeilWatch.app` + `soft_fast3d`)**:
  - *Paired 100 Hz `WristStick` Controller*: Viewing-plane wrist-roll steering (avoiding wrist-drop display sleep), `1.8g` orthogonal jerk-back recoil trigger with a `150 ms` pre-threshold steer-lock clamp so firing ordinance never swerves the bike, Double Tap primary pulse lasers, and wrist Taptic feedback.
  - *Standalone `320×240` ARM NEON Edition*: Pure-CPU SIMD Fast3D software rasterizer (`soft_fast3d`), 1-Lap Instant Hot-Lap grid launcher, Digital Crown paddle option, and nightstand Live 3D Attract Clock.
- **Four Reusable MIT Packages**: `Ptr32Arm64`, `WristStickKit`, `DuoDeckKit`, and `XG2AppleKit`.

---

## Repository Architecture

```text
machveil/
├── include/
│   └── xg2_apple_bridge.h          # Zero-dependency C ABI between runtime, Swift UIs, and WristLink UDP
├── packages/
│   ├── Ptr32Arm64/                 # LLVM pass plugin + 8 GiB Mach-O AArch64 base+offset 32-bit pointer runtime
│   ├── WristStickKit/              # 100 Hz wrist-roll steering, 1.8g recoil detector, 32B CRC-16 UDP transport
│   ├── DuoDeckKit/                 # Foldable dual-pane cockpit layout solver, simulator override & UIKit host
│   └── XG2AppleKit/                # Coherent telemetry relay, Mach-1 CoreHaptics engine, <2.5 KB Ghost URL codec
├── engine/
│   ├── apple_port/                 # First-party macOS/Apple Silicon C++ bridge & Retina bundle builder
│   └── soft_fast3d/                # Standalone 320×240 ARM NEON CPU F3DEX2 software rasterizer (zero GPU/SDL)
├── apps/
│   ├── iOS-Duo/                    # Native iOS Metal + EDR app with dual-pane cockpit, 2P tabletop & Ghost links
│   └── watchOS/                    # Two-mode watchOS app: 100 Hz WristStick controller & 30 fps NEON hot-lap
├── patches/
│   ├── xg2-decomp-apple-arm64.patch   # AArch64/Darwin runtime diff (zero decompiled src/*.c or audio filter files)
│   └── libultraship-apple-metal.patch # Incremental Metal Fast3D, readback, and main-thread SDL hardening diff
└── scripts/
    ├── bootstrap_engine.sh         # Idempotent pinned upstream checkout + verified patch & overlay installer
    ├── prepare_upstream_pr.sh      # Generates a clean vanilla macos-arm64 PR branch against jrnelluc/xg2-decomp@v1.0.3
    └── audit_github_safety.py      # Automated ROM-overlap, staged-index, binary, PII & symbol audit gate
```

---

## Prerequisites

- **macOS** on Apple Silicon (`arm64`)
- **Xcode** Command Line Tools & Apple SDKs (`macosx`, `iphoneos`, `iphonesimulator`, `watchos`, `watchsimulator`)
- **Homebrew** packages for the LLVM `__ptr32` compiler pass and macOS desktop target:
  ```bash
  brew install llvm cmake ninja pkg-config sdl3 glew libzip nlohmann-json tinyxml2 spdlog fmt
  ```

---

## Quickstart

### 1. Bootstrap Upstream Engine Sources
Clones `jrnelluc/xg2-decomp` (`359ee85e...`) and `Kenix3/libultraship` (`c6ecfdb4...`) into gitignored `engine/xg2-decomp/`, applies `patches/*.patch` and local AArch64 pointer transforms, verifies full checkout state digests, and installs `packages/Ptr32Arm64` and `engine/apple_port`:

```bash
./scripts/bootstrap_engine.sh
```

### 2. Build & Launch macOS App (`MachVeil.app`)
```bash
bash engine/apple_port/build_macos.sh
open "${MACHVEIL_ENGINE_DIR:-engine/xg2-decomp}/port/build-macos/MachVeil.app"
```
Runtime configuration, saves, and logs are stored in a verified writable user directory (`~/Library/Application Support/MachVeil`) so the signed `.app` bundle is never modified.

### 3. Run Standalone Swift Package Tests
```bash
(cd packages/WristStickKit && swift test)
(cd packages/DuoDeckKit && swift test)
(cd packages/XG2AppleKit && swift test)
```

### 4. Build iOS & Dual-Pane Cockpit App (`MachVeilDuo.app`)
```bash
# iOS Simulator
IOS_TARGET=simulator ./apps/iOS-Duo/build_ios_duo.sh

# iOS Device (ad-hoc cross-compile verification; pass CODESIGN_IDENTITY + CODESIGN_PROVISIONING_PROFILE to install)
IOS_TARGET=device ./apps/iOS-Duo/build_ios_duo.sh
```
Simulate foldable postures on any iPhone or Simulator via `SIMCTL_CHILD_DUODECK_SIM_POSTURE=clamshell@115`, `tabletop`, `tent@295`, or `full`. Hardware posture sensors on supported devices can be supplied externally through `DuoHardwarePostureRegistry`.

### 5. Build Apple Watch App (`MachVeilWatch.app`) & Verify `soft_fast3d`
```bash
./apps/watchOS/build_watchos.sh
XG2_ROM_PATH="/path/to/your/baserom.us.z64" ./engine/soft_fast3d/verify_macos.sh
```

### 6. Generate Clean Upstream `jrnelluc/xg2-decomp` PR Branch (`macos-arm64`)
```bash
./scripts/prepare_upstream_pr.sh
```
Stages a self-contained vanilla macOS `arm64` + Metal branch (`engine/upstream-pr-xg2-decomp/`, gitignored) off `jrnelluc/xg2-decomp@v1.0.3` with zero MachVeil branding or iOS/Watch/EDR extras.

### 7. Run the GitHub Safety Audit
```bash
python3 ./scripts/audit_github_safety.py --rom "/path/to/your/baserom.us.z64"
```

---

## Roadmap & Future Ideas

- **Upstream macOS `arm64` + Metal Support to `jrnelluc/xg2-decomp`**: Merge the clean, vanilla `macos-arm64` PR generated by `./scripts/prepare_upstream_pr.sh` (`Ptr32Arm64` + Darwin Mach preemption + Metal parity, zero extra features or `input.cpp` hooks) so official SkylineDrop builds run natively on macOS alongside Windows, Linux, and Steam Deck and remain aligned with upstream netplay.
- **Continuity Multi-Screen Cockpit (Mac / Apple TV Windshield + iPhone / Watch Deck)**: Pair an iPhone on a MagSafe stand as a dedicated lower telemetry console, live rear-view mirror, and `CoreHaptics` grip—optionally steered from Apple Watch—while a Mac or Apple TV drives a big-screen display.
- **Physical Hardware Calibration & Apple Watch Ultra Controls**: Tune wrist-roll curves and recoil thresholds against real-world 100 Hz Watch IMU traces, calibrate per-track XDR/OLED nit curves, and add Apple Watch Ultra Action Button nitro triggers and Watch-face Hot-Lap Launch Complications.
- **Standalone Open-Source Package Extraction**: Publish `Ptr32Arm64` (4-byte `__ptr32` pointer lowering on 64-bit Apple Silicon for any 32-bit console/PC decompilation), `WristStickKit`, and `DuoDeckKit` as standalone repositories for other game ports.
- **visionOS Spatial Diorama & Curved HDR Cinema**: Project the live 3D track spline and 12-bike race as a volumetric tabletop hologram beneath a curved virtual 120 Hz HDR screen.

---

## Credits & Acknowledgments

- **[`jrnelluc`](https://github.com/jrnelluc)** — Creator of **SkylineDrop** ([`jrnelluc/xg2-decomp`](https://github.com/jrnelluc/xg2-decomp)): the byte-matching C decompilation, 64-bit `P32` stored-pointer architecture, `gen_data.py` runtime ROM unpacker/relocator, deterministic `replay_test.py` fingerprint suite, high-frame-rate interpolation, CRT picture presets, and native Windows, Linux, and Steam Deck port upon which this Apple Silicon suite is built.
- **[`Kenix3`](https://github.com/Kenix3) & HarbourMasters Contributors** — [`libultraship`](https://github.com/Kenix3/libultraship) cross-platform windowing, resource, audio, and Fast3D backend framework.
- **Emill & MaikelChan** — `Fast3D` (`n64-fast3d-engine`) display-list interpreter foundation inside `libultraship`.

---

## License & Legal Disclaimer

All original code, packages, shaders, scripts, and portability modifications in this repository are released under the **MIT License** (see [`LICENSE`](LICENSE)); upstream MIT notices for patch baselines and `Ptr32Arm64` are included in [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md).

*Extreme-G 2* is a trademark and copyrighted work of **Throwback Entertainment Inc.** (originally published by **Acclaim Entertainment**). *Nintendo 64* is a registered trademark of **Nintendo Co., Ltd.** *Mac*, *iPhone*, *Apple Watch*, and *Metal* are trademarks of **Apple Inc.** This project is an unofficial, independent platform-engineering and interoperability effort and is **not** affiliated with, endorsed by, tested by, or sponsored by **SkylineDrop** (`jrnelluc/xg2-decomp`), **Throwback Entertainment**, **Acclaim**, **Nintendo**, or **Apple**.
