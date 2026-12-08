#!/usr/bin/env bash
set -euo pipefail

# Package a built `dolly` binary into a relocatable release tarball:
#   dolly-<tag>-<platform>.tar.gz
#
# Usage:
#   packaging/scripts/package-release.sh \
#     --tag v0.3.0 \
#     --platform linux-x86_64 \
#     --binary zig-out/bin/dolly \
#     --out-dir dist

TAG=""
PLATFORM=""
BINARY="zig-out/bin/dolly"
OUT_DIR="dist"
SDL3_LIB=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag) TAG="$2"; shift 2 ;;
    --platform) PLATFORM="$2"; shift 2 ;;
    --binary) BINARY="$2"; shift 2 ;;
    --out-dir) OUT_DIR="$2"; shift 2 ;;
    --sdl3-lib) SDL3_LIB="$2"; shift 2 ;;
    -h|--help)
      sed -n '3,14p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

if [[ -z "$TAG" || -z "$PLATFORM" ]]; then
  echo "ERROR: --tag and --platform are required." >&2
  exit 2
fi

if [[ ! -f "$BINARY" ]]; then
  echo "ERROR: binary not found at '$BINARY'." >&2
  exit 1
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ARCHIVE_NAME="dolly-${TAG}-${PLATFORM}"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

STAGE_DIR="${WORK_DIR}/${ARCHIVE_NAME}"
mkdir -p "${STAGE_DIR}/bin" "${STAGE_DIR}/lib" "${STAGE_DIR}/skills/dolly" "${STAGE_DIR}/licenses"

install -m 0755 "$BINARY" "${STAGE_DIR}/bin/dolly"
install -m 0644 "${REPO_ROOT}/LICENSE" "${STAGE_DIR}/LICENSE"
install -m 0644 "${REPO_ROOT}/THIRD_PARTY_NOTICES.md" "${STAGE_DIR}/THIRD_PARTY_NOTICES.md"
install -m 0644 "${REPO_ROOT}/README.md" "${STAGE_DIR}/README.md"
install -m 0644 "${REPO_ROOT}/skills/dolly/SKILL.md" "${STAGE_DIR}/skills/dolly/SKILL.md"
install -m 0644 "${REPO_ROOT}/licenses/OFL-PlusJakartaSans.txt" "${STAGE_DIR}/licenses/OFL-PlusJakartaSans.txt"
install -m 0644 "${REPO_ROOT}/licenses/OFL-JetBrainsMono.txt" "${STAGE_DIR}/licenses/OFL-JetBrainsMono.txt"

case "$PLATFORM" in
  linux-*)
    if [[ -z "$SDL3_LIB" ]]; then
      SDL3_LIB="$(ldd "${STAGE_DIR}/bin/dolly" | awk '/libSDL3\.so\.0/ { print $3; exit }')"
    fi
    if [[ -z "$SDL3_LIB" || ! -e "$SDL3_LIB" ]]; then
      echo "ERROR: could not locate libSDL3.so.0 via ldd (pass --sdl3-lib)." >&2
      exit 1
    fi
    SDL3_REAL="$(readlink -f "$SDL3_LIB")"
    install -m 0755 "$SDL3_REAL" "${STAGE_DIR}/lib/libSDL3.so.0"

    # Strip any build-host RPATH entries (e.g. /usr/local/lib from pkg-config) so
    # RUNPATH is strictly $ORIGIN/../lib and always prefers the bundled libSDL3.so.0.
    CURRENT_RPATH="$(readelf -d "${STAGE_DIR}/bin/dolly" | sed -nE 's/.*\((RUNPATH|RPATH)\)[[:space:]]+Library (runpath|rpath): \[(.*)\]/\3/p' | head -n 1)"
    # shellcheck disable=SC2016
    if [[ "$CURRENT_RPATH" != '$ORIGIN/../lib' ]]; then
      if command -v patchelf >/dev/null 2>&1; then
        # shellcheck disable=SC2016
        patchelf --set-rpath '$ORIGIN/../lib' "${STAGE_DIR}/bin/dolly"
      else
        echo "ERROR: bin/dolly RUNPATH is '${CURRENT_RPATH:-<none>}', expected '\$ORIGIN/../lib' (build with -Drelocatable=true or install patchelf)." >&2
        exit 1
      fi
    fi

    echo "==> Verifying Linux RUNPATH and bundled libSDL3.so.0"
    readelf -d "${STAGE_DIR}/bin/dolly" | grep -E 'RUNPATH|RPATH'
    FINAL_RPATH="$(readelf -d "${STAGE_DIR}/bin/dolly" | sed -nE 's/.*\((RUNPATH|RPATH)\)[[:space:]]+Library (runpath|rpath): \[(.*)\]/\3/p' | head -n 1)"
    # shellcheck disable=SC2016
    if [[ "$FINAL_RPATH" != '$ORIGIN/../lib' ]]; then
      echo "ERROR: expected RUNPATH '\$ORIGIN/../lib', got '${FINAL_RPATH:-<none>}'." >&2
      exit 1
    fi
    RESOLVED_SDL="$(ldd "${STAGE_DIR}/bin/dolly" | awk '/libSDL3\.so\.0/ { print $3; exit }')"
    RESOLVED_SDL_REAL="$(readlink -f "$RESOLVED_SDL")"
    EXPECTED_SDL_REAL="$(readlink -f "${STAGE_DIR}/lib/libSDL3.so.0")"
    echo "    libSDL3.so.0 => ${RESOLVED_SDL_REAL}"
    if [[ "$RESOLVED_SDL_REAL" != "$EXPECTED_SDL_REAL" ]]; then
      echo "ERROR: expected ldd to resolve libSDL3.so.0 to '${EXPECTED_SDL_REAL}', got '${RESOLVED_SDL_REAL}'." >&2
      exit 1
    fi
    ;;

  macos-*)
    bundle_macos_dylib() {
      local pattern="$1"
      local soname="$2"
      local current_ref
      current_ref="$(otool -L "${STAGE_DIR}/bin/dolly" | awk -v pat="$pattern" '$1 ~ pat { print $1; exit }')"
      if [[ -z "$current_ref" ]]; then
        echo "ERROR: expected Mach-O dependency matching '${pattern}' in bin/dolly." >&2
        otool -L "${STAGE_DIR}/bin/dolly" >&2
        exit 1
      fi

      local real_path="$current_ref"
      if [[ "$real_path" == @rpath/* ]]; then
        for dir in "${HOMEBREW_PREFIX:-/opt/homebrew}/lib" /opt/homebrew/lib /usr/local/lib; do
          if [[ -e "${dir}/${soname}" ]]; then
            real_path="${dir}/${soname}"
            break
          fi
        done
      fi
      real_path="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$real_path")"
      if [[ ! -f "$real_path" ]]; then
        echo "ERROR: resolved dylib not found at '${real_path}'." >&2
        exit 1
      fi

      install -m 0755 "$real_path" "${STAGE_DIR}/lib/${soname}"
      install_name_tool -id "@rpath/${soname}" "${STAGE_DIR}/lib/${soname}"
      install_name_tool -change "$current_ref" "@rpath/${soname}" "${STAGE_DIR}/bin/dolly"
    }

    bundle_macos_dylib 'libSDL3\.0\.dylib' 'libSDL3.0.dylib'
    bundle_macos_dylib 'libpng16\.16\.dylib' 'libpng16.16.dylib'

    # Strip Homebrew/local build rpaths and ensure exactly one @loader_path/../lib entry.
    for old_rpath in /opt/homebrew/lib /usr/local/lib; do
      if otool -l "${STAGE_DIR}/bin/dolly" | grep -Fq "path ${old_rpath} "; then
        install_name_tool -delete_rpath "$old_rpath" "${STAGE_DIR}/bin/dolly"
      fi
    done
    if ! otool -l "${STAGE_DIR}/bin/dolly" | grep -Fq 'path @loader_path/../lib '; then
      install_name_tool -add_rpath '@loader_path/../lib' "${STAGE_DIR}/bin/dolly"
    fi

    codesign --force --sign - "${STAGE_DIR}/lib/libSDL3.0.dylib"
    codesign --force --sign - "${STAGE_DIR}/lib/libpng16.16.dylib"
    codesign --force --sign - "${STAGE_DIR}/bin/dolly"

    echo "==> Verifying macOS Mach-O dependencies"
    otool -L "${STAGE_DIR}/bin/dolly"
    if otool -L "${STAGE_DIR}/bin/dolly" "${STAGE_DIR}/lib/"*.dylib | grep -E '/opt/homebrew|/usr/local'; then
      echo "ERROR: non-relocatable Homebrew/local library reference remains." >&2
      exit 1
    fi
    ;;

  *)
    echo "ERROR: unsupported platform '${PLATFORM}' (expected linux-* or macos-*)." >&2
    exit 2
    ;;
esac

mkdir -p "$OUT_DIR"
OUT_TARBALL="${OUT_DIR}/${ARCHIVE_NAME}.tar.gz"
tar -C "$WORK_DIR" -czf "$OUT_TARBALL" "$ARCHIVE_NAME"

if command -v sha256sum >/dev/null 2>&1; then
  sha256sum "$OUT_TARBALL"
else
  shasum -a 256 "$OUT_TARBALL"
fi
