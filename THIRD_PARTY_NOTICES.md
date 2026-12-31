# Third-party notices

Dolly itself is [MIT licensed](LICENSE). It builds on the work below.

## Compiled into the `dolly` binary

| Component | License | Notes |
| :--- | :--- | :--- |
| [Kiln](https://github.com/0xBreadguy/kiln) | MIT, © 2026 BREAD (0xBreadguy) | UI, GPU and headless host. Fetched at build time from the pinned tag in `build.zig.zon` |
| [Clay](https://github.com/nicbarker/clay) | zlib/libpng, © 2024 Nic Barker | Layout engine, modified and vendored by Kiln |
| [Plus Jakarta Sans](https://github.com/tokotype/PlusJakartaSans) | SIL OFL 1.1, © 2020 The Plus Jakarta Sans Project Authors | Rasterized into the studio font atlas. [License text](licenses/OFL-PlusJakartaSans.txt) |
| [JetBrains Mono](https://github.com/JetBrains/JetBrainsMono) | SIL OFL 1.1, © 2020 The JetBrains Mono Project Authors | Rasterized into the studio font atlas. [License text](licenses/OFL-JetBrainsMono.txt) |

## Used at build time

Kiln's `kiln-bake-atlas` uses [stb_truetype](https://github.com/nothings/stb) (MIT or public domain, Sean Barrett) to rasterize the fonts. Only the resulting atlas ships in `dolly`.

## Linked from your system (or bundled in release archives)

These aren't vendored in this repository; source builds link against whatever your system provides. Prebuilt release archives bundle `libSDL3` (Linux and macOS) and `libpng16` (macOS) alongside `bin/dolly` under their licenses below.

| Library | License |
| :--- | :--- |
| [SDL3](https://github.com/libsdl-org/SDL) (desktop binary only) | zlib |
| [libpng](http://www.libpng.org/pub/png/libpng.html) | PNG Reference Library License v2 |
| [zlib](https://zlib.net) | zlib |
| EGL / GLESv2 | Whatever your GPU driver ships (Mesa is MIT) |

## Run as separate programs

Dolly calls these as external processes and doesn't include or link them. Their licenses apply to the copies you install.

- [FFmpeg](https://ffmpeg.org) (`ffmpeg`, `ffprobe`): LGPL or GPL depending on how your build was configured
- [Node.js](https://nodejs.org) and Chromium / Google Chrome, used only by `dolly capture`
