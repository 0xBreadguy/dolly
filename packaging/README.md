# Release packaging (GitHub Releases, Homebrew, AUR)

Dolly's release workflow ([`.github/workflows/release.yml`](../.github/workflows/release.yml)) builds relocatable prebuilt archives so users can install Dolly without installing Zig `0.17.1`.

## What each release ships

Running on any `v*` tag push (or manual `workflow_dispatch`):

| Asset | Target | Bundled runtime libs | Host deps needed |
| :--- | :--- | :--- | :--- |
| `dolly-<tag>-macos-arm64.tar.gz` | Apple Silicon macOS 15+ | `libSDL3.0.dylib`, `libpng16.16.dylib` (`@loader_path/../lib`, ad-hoc signed) | `ffmpeg` (`brew install ffmpeg`) |
| `dolly-<tag>-linux-x86_64.tar.gz` | Linux x86_64 (glibc 2.39+) | `libSDL3.so.0` (`$ORIGIN/../lib`) | `ffmpeg`, `libpng16`, `zlib`, Mesa EGL/GLES3 |
| `dolly-<tag>-linux-aarch64.tar.gz` | Linux arm64 (glibc 2.39+) | `libSDL3.so.0` (`$ORIGIN/../lib`) | `ffmpeg`, `libpng16`, `zlib`, Mesa EGL/GLES3 |
| `SHA256SUMS.txt` | All archives | — | — |
| `dolly.rb` | Homebrew formula | Rendered with exact release SHA-256s | — |
| `PKGBUILD`, `SRCINFO` | Arch AUR `dolly-bin` | Rendered with exact release SHA-256s (save `SRCINFO` as `.SRCINFO` in the AUR repo) | — |

Every archive also includes `LICENSE`, `THIRD_PARTY_NOTICES.md`, `licenses/` (OFL font licenses), `README.md`, and `skills/dolly/SKILL.md`.

## Cutting or backfilling a release

- **New release:** bump `.version` in `build.zig.zon`, merge to `master`, and push tag `vX.Y.Z`. `.github/workflows/release.yml` builds, standalone-tests, checksums, and attaches all assets to the GitHub Release automatically.
- **Backfill an existing tag (e.g. `v0.3.0`):** run `gh workflow run release.yml -f tag=v0.3.0` from a commit whose `build.zig.zon` version matches `0.3.0`.
- **Dry run (no GitHub Release mutation):** `gh workflow run release.yml -f publish_release=false` builds all three archives and uploads them as workflow artifacts.

## Homebrew tap (`0xBreadguy/homebrew-tap`)

1. Create a public repo named `0xBreadguy/homebrew-tap` with a `Formula/` directory.
2. Copy the release's `dolly.rb` asset (or regenerate via `packaging/scripts/render-packages.sh --tag vX.Y.Z --checksums SHA256SUMS.txt`) to `Formula/dolly.rb` and push.
3. Optional full automation: add a repository secret `HOMEBREW_TAP_TOKEN` (fine-grained PAT with `Contents: Read and write` on `0xBreadguy/homebrew-tap`) in `0xBreadguy/dolly`. Subsequent releases update `Formula/dolly.rb` automatically.

Once published, users install with:

```bash
brew install 0xBreadguy/tap/dolly
```

## AUR (`dolly-bin`)

1. Ensure your AUR SSH key is configured (`aur@aur.archlinux.org`).
2. Clone the AUR package repo: `git clone ssh://aur@aur.archlinux.org/dolly-bin.git`.
3. Copy the release's `PKGBUILD` and `SRCINFO` (renamed to `.SRCINFO`) assets into that checkout (or regenerate with `packaging/scripts/render-packages.sh`).
4. Verify locally with `makepkg -si` and push to `aur.archlinux.org`.

Once published, Arch/Omarchy users install with:

```bash
yay -S dolly-bin
# or: paru -S dolly-bin
```

## Local packaging & verification

```bash
zig build -Doptimize=ReleaseFast -Drelocatable=true -Dcpu=baseline
packaging/scripts/package-release.sh \
  --tag v0.3.0 \
  --platform linux-x86_64 \
  --binary zig-out/bin/dolly \
  --out-dir dist
```
