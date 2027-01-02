# GitHub Action

Dolly ships a composite GitHub Action at the repository root (`action.yml`) for rendering and verifying 3D UI product films headlessly in CI.

On Linux runners (`ubuntu-24.04` x86_64 and `ubuntu-24.04-arm` aarch64), the action downloads a pinned Dolly release tarball, verifies its SHA-256 against `SHA256SUMS.txt` before extracting, configures headless software rendering (`LIBGL_ALWAYS_SOFTWARE=1`, `EGL_PLATFORM=surfaceless`), and runs the full check-and-render pipeline:

1. `dolly doctor --json` -> `<out_dir>/doctor.json`
2. `dolly validate <project> [--strict] --json` -> `<out_dir>/validate.json` (fails fast before rendering if invalid)
3. `dolly render` (or `dolly deliver --spec ... --json` when `deliver-spec` is set), with atomic output publication, optional `manifest.json`, and `verify-cues.json`
4. Optional GPU contact cut sheet (`<out_dir>/cut-sheet.png` and `<out_dir>/cut-sheet.json`)
5. Artifact upload via a SHA-pinned `actions/upload-artifact`

## Quick start (PR review film)

Render a 1080p H.264 review film, GPU contact sheet, manifest, and cue/loudness verification report on pull requests whenever a stage changes:

```yaml
name: PR Review Film

on:
  pull_request:
    paths:
      - 'demo/**'

permissions:
  contents: read

jobs:
  render-film:
    runs-on: ubuntu-24.04
    timeout-minutes: 20
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7
        with:
          persist-credentials: false

      - id: film
        uses: 0xBreadguy/dolly@v0.7.0
        with:
          project: demo
          version: v0.7.0
          preset-size: 1080p
          taps: '64'
          codec: h264
          cut-sheet: 'true'
          manifest: 'true'
          verify-cues: 'true'
          strict-validate: 'true'
          artifact-name: pr-review-film-${{ github.event.pull_request.number }}
```

The composite action first ships in `v0.7.0`. The `uses` tag selects the action code. The `version` input selects the Dolly binary to download. Pin both to a release that supports the features you use. The action rejects `latest`.

## Multi-target delivery (`deliver-spec`)

To render multiple aspect ratios, codecs, or poster stills from one validated stage, pass a `deliverables.json` file to `deliver-spec`:

```yaml
      - id: deliver
        uses: 0xBreadguy/dolly@v0.7.0
        with:
          project: demo
          version: v0.7.0
          deliver-spec: demo/deliverables.json
          cut-sheet: 'true'
          strict-validate: 'true'
          artifact-name: release-deliverables
          retention-days: '14'
```

When `deliver-spec` is set, the action runs `dolly deliver <project> --spec <deliver-spec> --json`, writes `<out_dir>/deliver.json`, checks that every target output, poster, manifest, and verification report in `deliver.json` is non-empty, and includes all of them in the uploaded artifact. With `"otio": true` on a target, the artifact also includes the `.otio` timeline and its referenced WAV files. Keep the sibling `<target>.audio/` directory beside the timeline when you unpack it.

Single-render inputs (`preset-size`, `taps`, `codec`, `frames`, `manifest`, `verify-cues`) are governed by the spec file instead.

## Pre-installed or self-hosted runners (`dolly-bin`)

If you already built Dolly in an earlier step or run on a macOS / self-hosted runner with `dolly` installed, pass `dolly-bin` to skip downloading from GitHub Releases:

```yaml
      - id: film
        uses: 0xBreadguy/dolly@v0.7.0
        with:
          project: demo
          dolly-bin: ./zig-out/bin/dolly
          preset-size: 1280x720
          taps: '32'
          frames: 0..60
```

Automatic release download supports `linux-x86_64` and `linux-aarch64` runners. Non-Linux hosts (such as macOS runners) require `dolly-bin`.

## Inputs

| Input | Default | Description |
| :--- | :--- | :--- |
| `project` | `.` | Path to the Dolly project directory containing `stage.json`. |
| `version` | `v0.6.0` | Pinned Dolly release tag to download (`vX.Y.Z`). Ignored when `dolly-bin` is set. Floating `latest` is rejected. |
| `repository` | `0xBreadguy/dolly` | GitHub `owner/repo` hosting the release archives and `SHA256SUMS.txt`. |
| `dolly-bin` | `""` | Path to a pre-installed `dolly` executable (skips release download). |
| `out` | `<project>/out/film.mp4` | Output video path (`film.mov` by default when `codec` is `prores4444`). |
| `preset-size` | `1080p` | Output resolution: `1080p`, `4k`, or `WxH`. Ignored when `deliver-spec` is set. |
| `taps` | `64` | Depth-of-field tap count (`1..256`, no leading zeros). Ignored when `deliver-spec` is set. |
| `codec` | `h264` | Video codec: `h264`, `hevc10`, or `prores4444`. Ignored when `deliver-spec` is set. |
| `frames` | `""` | Optional frame range (`a..b`, `a..=b`, `a..`, `..b`). Ignored when `deliver-spec` is set. |
| `cut-sheet` | `true` | Render a GPU cut sheet (`<out_dir>/cut-sheet.png` and `cut-sheet.json`). |
| `manifest` | `true` | Write `<out_dir>/manifest.json` in single-render mode. |
| `verify-cues` | `true` | Enforce post-render cue and loudness verification (`<out_dir>/verify-cues.json`) in single-render mode. |
| `strict-validate` | `true` | Run `dolly validate --strict` so warnings fail the job before rendering. |
| `deliver-spec` | `""` | Path to a `deliverables.json` spec for `dolly deliver --json`. |
| `upload-artifact` | `true` | Upload the rendered video and verification reports via `actions/upload-artifact`. |
| `artifact-name` | `dolly-film` | Artifact name passed to `actions/upload-artifact`. |
| `retention-days` | `7` | Artifact retention period in days. |

## Outputs

| Output | Description |
| :--- | :--- |
| `video-path` | Rendered video path (empty when `deliver-spec` is used). |
| `cut-sheet-path` | GPU cut sheet PNG path (empty when `cut-sheet` is `false`). |
| `cut-sheet-report-path` | Cut sheet JSON report path (empty when `cut-sheet` is `false`). |
| `verify-report-path` | `verify-cues.json` path (empty when `verify-cues` is `false` or `deliver-spec` is used). |
| `manifest-path` | `manifest.json` path (empty when `manifest` is `false` or `deliver-spec` is used). |
| `doctor-json-path` | `doctor.json` path from `dolly doctor --json`. |
| `validate-json-path` | `validate.json` path from `dolly validate --json`. |
| `deliver-json-path` | `deliver.json` path from `dolly deliver --json` (empty when `deliver-spec` is unset). |
| `dolly-version` | Semantic version string reported by `dolly --version` (for example `0.6.0`). |

If validation or cue verification fails, the action still uploads any diagnostic JSON files written up to that point (`doctor.json`, `validate.json`, `verify-cues.json`) when `upload-artifact` is `true`, while still failing the step.

## Security and runtime notes

- **No inline input interpolation:** `action.yml` passes every input through `env:` into `packaging/scripts/run-action.sh` rather than expanding `${{ inputs.* }}` inside inline shell scripts.
- **Verified downloads:** Release archives are downloaded alongside `SHA256SUMS.txt` over TLS 1.2+, checked with exact literal filename matching and `sha256sum -c --strict` before extraction, scanned for tar path traversal, and checked against `dolly --version`.
- **Linux headless dependencies:** On Linux runners without `ffmpeg`, `libegl1`, `libgles2`, `libgl1-mesa-dri`, or `libpng16`, the script installs the missing runtime packages via `apt-get` only when `apt-get` and root/passwordless `sudo` are available.
- **Out of scope for v1:** Live browser capture (`dolly capture`), authenticated preview URLs, and posting pull request comments are intentionally left to separate workflow steps.

## Testing locally

Verify the action runner end-to-end against a local `dolly` binary:

```bash
bash packaging/scripts/test-action.sh
```
