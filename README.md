<h1><img src="https://github.com/user-attachments/assets/51bdadc4-7c38-4a4a-acab-08583df7b18b" width="64" height="64" align="middle" alt=""> MachVeil</h1>

**Extreme-G 2 on Apple Silicon.** Race on a Mac, turn an iPhone into a cockpit, or steer with a roll of your wrist.

![MachVeil running in Metal on macOS. A bike leaves a red trail around a moonlit bend at Aquanor.](https://github.com/user-attachments/assets/e126af48-9dbf-495f-b8c4-95120b1b7e34)

**Why this racer?** In 1998, four friends could split one TV and chase each other through twisting tunnels on armed superbikes. But the best trick in *Extreme-G 2* was the silence. Break the sound barrier and you hear a boom, then the race goes quiet. MachVeil Duo puts that moment in your hand. The phone vibrates harder as you accelerate, gives one sharp kick at Mach 1, then goes still.

[Build on Mac](#build-on-mac) · [iPhone and Watch](#iphone-and-watch) · [Reusable packages](#reusable-packages)

MachVeil is an independent project by Anurag Ojha, built on [jrnelluc’s N64 decompilation](https://github.com/jrnelluc/xg2-decomp/tree/v1.0.3). **Bring your own US cartridge backup.** This repository ships source and patches only.

## Build on Mac

The Mac version runs natively on arm64 with Metal. Start with an Apple Silicon Mac, Xcode and Homebrew. From the repository root, run

```bash
brew install llvm cmake ninja pkg-config sdl3 glew libzip nlohmann-json tinyxml2 spdlog fmt
./scripts/bootstrap_engine.sh
bash engine/apple_port/build_macos.sh
open "${MACHVEIL_ENGINE_DIR:-engine/xg2-decomp}/port/build-macos/MachVeil.app"
```

Choose your own *Extreme-G 2* (USA) ROM at first launch. Saves, settings and logs live in `~/Library/Application Support/MachVeil`.

<details>
<summary>ROM checksum and engine versions</summary>

The big-endian `.z64` is 12,582,912 bytes. Its SHA-256 is `0b5d9904cf45a92396396308506da0ae258afe44a902c96e50d0ff4969c67500`.

[Bootstrap](scripts/bootstrap_engine.sh) prepares [xg2-decomp](https://github.com/jrnelluc/xg2-decomp/tree/359ee85ebd18d80f11dda5e79478cf9d625508ee) and [libultraship](https://github.com/Kenix3/libultraship/tree/c6ecfdb491cc3a0d08aa04eff2f17f0bf5946297) in the ignored `engine/xg2-decomp/` directory. Keep local edits outside that generated checkout. The script can reset it when it reapplies the [Apple patches](patches).

</details>

## iPhone and Watch

- **[MachVeil Duo](apps/iOS-Duo)** puts the road above the controls, radar and live rear-view mirror. In tabletop mode the second view rotates 180° so two players can sit opposite each other. Share a ghost lap with an `xg2://ghost/v1` link.
- **[MachVeil Watch](apps/watchOS)** steers the paired game with wrist motion. In standalone mode, the [software renderer](engine/soft_fast3d) draws a 320 × 240 race on the CPU using ARM NEON. Steer with the Digital Crown.

<details>
<summary>Build for Simulator or device</summary>

Build the Mac target first. Both scripts use its LLVM plugin and generated sources. Install the iOS and watchOS SDKs in Xcode.

```bash
IOS_TARGET=simulator ./apps/iOS-Duo/build_ios_duo.sh
IOS_TARGET=device ./apps/iOS-Duo/build_ios_duo.sh
./apps/watchOS/build_watchos.sh
```

The Watch script builds both targets. Installing the iOS build on hardware requires a signing identity and provisioning profile. In Simulator, set `SIMCTL_CHILD_DUODECK_SIM_POSTURE` to `clamshell@115`, `tabletop`, `tent@295` or `full` when launching with `simctl`. These are simulated layouts.

</details>

## Reusable packages

| Package | What it does |
| --- | --- |
| [Ptr32Arm64](packages/Ptr32Arm64) | Preserves four-byte pointers in the original data structures on 64-bit Apple Silicon. |
| [WristStickKit](packages/WristStickKit) | Turns wrist motion into steering and firing inputs and sends them in 32-byte packets. |
| [DuoDeckKit](packages/DuoDeckKit) | Places the track and controls around a simulated fold or across a shared screen. |
| [XG2AppleKit](packages/XG2AppleKit) | Connects the [engine bridge](include/xg2_apple_bridge.h) to Swift telemetry, haptics and ghost laps. |

<details>
<summary>Run tests and check a contribution</summary>

The three Swift packages can be tested without a ROM.

```bash
swift test --package-path packages/WristStickKit
swift test --package-path packages/DuoDeckKit
swift test --package-path packages/XG2AppleKit
```

After building the Mac target, use your local backup to check the Watch renderer on macOS and audit the repository for game data.

```bash
XG2_ROM_PATH="/path/to/baserom.us.z64" ./engine/soft_fast3d/verify_macos.sh
python3 scripts/audit_github_safety.py --rom "/path/to/baserom.us.z64"
```

The [upstream preparation script](scripts/prepare_upstream_pr.sh) isolates the Mac port for review. It resets and cleans its output directory, which defaults to `engine/upstream-pr-xg2-decomp/`.

</details>

## Credits and license

[jrnelluc](https://github.com/jrnelluc) built **SkylineDrop**, the byte-matching decompilation and native port behind MachVeil, including its pointer model, ROM loader and replay tests. Thanks to [Kenix3 and the HarbourMasters contributors](https://github.com/Kenix3/libultraship) for libultraship, and to Emill and MaikelChan for Fast3D. Please direct MachVeil questions and bug reports to [this repository](https://github.com/anuragojha/machveil/issues).

Original code, packages, shaders and portability patches are [MIT licensed](LICENSE). See [third-party notices](THIRD_PARTY_NOTICES.md) for upstream credits and terms. The license grants no rights to the game, its artwork, trademarks or ROM data. The screenshot above shows a local build. No ROM, extracted assets, audio banks or decompiled game translation units are included. Use a legally obtained personal backup for non-commercial interoperability. Local game builds are intended for personal use only.

*Extreme-G 2* belongs to Throwback Entertainment and was originally published by Acclaim. MachVeil is unofficial and independent of the upstream project, its maintainers, the rights holders, Nintendo and Apple.
