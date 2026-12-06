## What changed

<!-- One or two sentences on what this does and why. Link the milestone or issue if there is one. -->

## How it was checked

- [ ] `zig fmt --check build.zig build.zig.zon src` passes
- [ ] `DOLLY_TEST_STRICT=1 zig build test` passes (strict, so GPU/ffmpeg tests can't silently skip)
- [ ] `zig build -Doptimize=ReleaseFast` builds
- [ ] Smoke render looks right (`dolly render <dir> --still 0.0 ...`), stills attached below if the image changed

Check these when they apply:

- [ ] Audio changes: two bounces of the same stage still produce the same `master.wav` SHA-256
- [ ] `stage.json` changes: `schemas/` and `ARCHITECTURE.md` updated, older projects still load and round-trip
- [ ] Studio changes: `dolly open <dir> --verify-studio <out_dir>` screenshots attached
- [ ] Kiln bump: `build.zig.zon` URL and hash updated together

## Screenshots / output

<!-- Before/after stills, sound sheets, verify-cues.json or report.json excerpts. -->
