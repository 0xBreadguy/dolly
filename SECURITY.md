# Security

## Reporting a vulnerability

Please report security problems privately through GitHub's [private vulnerability reporting](https://github.com/0xBreadguy/dolly/security/advisories/new) rather than a public issue. Include what you ran, what happened, and a project or file that reproduces it if you can.

Dolly is pre-1.0, so fixes land on `master`; there are no separately maintained release branches yet.

## What to keep in mind

Dolly is a local tool and runs with your user's permissions. A few parts deserve care:

- **Projects aren't sandboxed.** Opening a `stage.json` makes Dolly read the frames, clips and audio it points to, and media is decoded by your installed `ffmpeg`/`ffprobe`. Treat a project from someone else like any other file you'd open in a media tool.
- **`dolly capture` runs a real browser.** It drives headless Chromium against the URL and script you give it, with a throwaway profile. Chromium's sandbox stays on unless you're running as root or set `DOLLY_NO_SANDBOX=1`.
- **`dolly mcp` trusts its client.** The server only talks over stdio and opens no network port, but whatever drives it can write PNGs, WAVs and videos to any path your user can write (`png_path`, `out_path` and `report_path` aren't confined to the project folder yet) and can change `stage.json`. Only connect agents you'd trust with that.
- **Headless studio writes are confined.** Since Kiln v0.4.0, `dolly open --verify-studio` writes its screenshots only inside the output directory you pass.

Reports about any of these, especially ways to escape the project folder or crash a decoder with a crafted file, are welcome.
