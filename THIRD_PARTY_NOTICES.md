# Third-Party Notices

**MachVeil** (`MachVeil.app`, `MachVeilDuo.app`, `MachVeilWatch.app`) is an unofficial, independent Apple Silicon project by Anurag Ojha, based on `jrnelluc`'s SkylineDrop (`jrnelluc/xg2-decomp`). It is **not** affiliated with, endorsed by, tested by, or supported by SkylineDrop or `jrnelluc`.

Original Apple platform packages, UIs, scripts, and portability modifications in this repository are licensed under the **MIT License** (see [`LICENSE`](LICENSE)).

No ROM images, extracted game media, decompiled game translation units (`src/*.c`), or ROM-derived audio filter sources (`audio_alsyn.c`, `audio_alseq.c`, `audio_alfilters.c`) are redistributed in this repository.

Unified patch files (`patches/*.patch`) and `packages/Ptr32Arm64/src/xg2_ptr32.cpp` contain diff context and MIT-licensed PC port infrastructure excerpts derived from `jrnelluc/xg2-decomp` and `Kenix3/libultraship`, whose full copyright and permission notices are reproduced verbatim below.

---

## 1. Upstream MIT Projects (Patch Baselines & Local Bootstrap Inputs)

### `jrnelluc/xg2-decomp` (PC Port Infrastructure & Patch Context)
- **Source**: https://github.com/jrnelluc/xg2-decomp
- **Pinned Revision**: `ccdb370915a1352022ba20c433329c05e4c4b3a3`
- **Role in Git**: MIT-licensed PC port infrastructure excerpts in `patches/xg2-decomp-apple-arm64.patch`, `patches/libultraship-apple-metal.patch` (incremental over `port/patches/libultraship.patch`), and the x86-64/Linux base pass extended in `packages/Ptr32Arm64/src/xg2_ptr32.cpp`.
- **Role in Local Builds**: Cloned locally into gitignored `engine/xg2-decomp/` by `scripts/bootstrap_engine.sh` and compiled locally into `macOS`, `iOS`, `watchOS`, and `soft_fast3d` verification builds.

```text
MIT License

Copyright (c) 2026 jrnelluc and the xg2-decomp contributors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

This licence covers the original code and documentation in this repository only.
It grants no rights to Extreme-G 2 itself or to any of its data (code, graphics,
sound, music or levels), which remain the property of their owners and are not
part of this repository. The third-party libraries the PC port is built with keep
their own licences (see THIRD_PARTY.txt in each release).
```

---

### `Kenix3/libultraship` (Fast3D / Metal / SDL Windowing Infrastructure & Patch Context)
- **Source**: https://github.com/Kenix3/libultraship
- **Pinned Revision**: `c6ecfdb491cc3a0d08aa04eff2f17f0bf5946297`
- **Role in Git**: MIT-licensed diff context and adapted Metal/SDL backend excerpts in `patches/libultraship-apple-metal.patch`.
- **Role in Local Builds**: Cloned locally into gitignored `engine/xg2-decomp/port/libultraship/` by `scripts/bootstrap_engine.sh` and linked into the macOS desktop client.

```text
MIT License

Copyright (c) 2022 kenix3 kenixwhisperwind@gmail.com

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

### `Fast3D` (`libultraship/src/fast`)
- **Source**: Bundled inside `Kenix3/libultraship` (`src/fast/LICENSE.txt`, derived from `Emill/n64-fast3d-engine`)
- **Role in Git**: MIT-licensed Fast3D interpreter and Metal backend excerpts in `patches/libultraship-apple-metal.patch`.

```text
MIT License

Copyright (c) 2020 Emill, MaikelChan

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

---

## 2. Libraries Linked or Fetched During Local macOS Builds

None of the following libraries are stored in this Git repository. When building the macOS desktop client locally (`engine/apple_port/build_macos.sh`), CMake links against or fetches:

- **SDL3** (`libsdl-org/SDL`) — **zlib License**
- **GLEW** (`nigels-com/glew`) — **Modified BSD / MIT License** (linked by `libultraship`'s CMake configuration on macOS alongside Metal)
- **Dear ImGui** (`ocornut/imgui`) — **MIT License** (`Copyright (c) 2014-2025 Omar Cornut`)
- **Roboto Medium Font** (bundled by Dear ImGui) — **Apache License 2.0** (`Copyright 2011 Google Inc.`)
- **metal-cpp** (Apple C++ Metal wrapper headers fetched by `libultraship`) — **Apache License 2.0** (`Copyright 2020-2024 Apple Inc.`)
- **stb (`stb_vorbis.c` / `stb_image.h`)** (`nothings/stb`) — **MIT License or Public Domain (Unlicense)** (`Sean Barrett`)
- **spdlog** (`gabime/spdlog`) — **MIT License** (`Copyright (c) 2016 Gabi Melman`)
- **fmt** (`fmtlib/fmt`) — **MIT License** (`Copyright (c) 2012-present, Victor Zverovich`)
- **nlohmann/json** (`nlohmann/json`) — **MIT License** (`Copyright (c) 2013-2025 Niels Lohmann`)
- **tinyxml2** (`leethomason/tinyxml2`) — **zlib License**
- **libzip** (`nih-at/libzip`) — **BSD 3-Clause License** (`Copyright (C) 1999-2024 Dieter Baron and Thomas Klausner`)
- **zlib** (`madler/zlib`) — **zlib License** (`Copyright (C) 1995-2024 Jean-loup Gailly and Mark Adler`)
- **Monocypher** (`LoupVaillant/Monocypher`) — **BSD 2-Clause License or CC0-1.0** (`Loup Vaillant`)
- **prism-processor** (`KiritoDv/prism-processor`) — **MIT License**
- **BS::thread_pool** (`bshoshany/thread-pool`) — **MIT License** (`Copyright (c) 2024 Barak Shoshany`)

---

## 3. Local Build Inputs for iOS, watchOS & `soft_fast3d` Targets

- **Distributed in Git**: MIT-licensed sources (`apps/iOS-Duo`, `apps/watchOS`, `engine/soft_fast3d`, `packages/WristStickKit`, `packages/DuoDeckKit`, `packages/XG2AppleKit`, and `include/xg2_apple_bridge.h` as first-party MIT code by `Anurag Ojha`, plus `packages/Ptr32Arm64` under dual MIT copyright by `jrnelluc and the xg2-decomp contributors` and `Anurag Ojha`).
- **Linked Locally at Build Time**: After `./scripts/bootstrap_engine.sh` populates gitignored `engine/xg2-decomp/`, local builds of `apps/iOS-Duo/build_ios_duo.sh`, `apps/watchOS/build_watchos.sh`, and `engine/soft_fast3d/verify_macos.sh` compile and link the local `xg2-decomp` game/runtime archives (`libxg2game*.a` and runtime translation units, plus `port/third_party/stb/stb_vorbis.c` on `watchOS` and `soft_fast3d`), together with Apple system frameworks (`Metal`, `UIKit`, `SwiftUI`, `WatchKit`, `CoreMotion`, `CoreHaptics`, `AudioToolbox`, `AVFoundation`, `Network`, `UniformTypeIdentifiers`, and system `libz`).
