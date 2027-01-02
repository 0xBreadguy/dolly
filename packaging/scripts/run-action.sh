#!/usr/bin/env bash
set -euo pipefail

# Official GitHub Action runner for Dolly (action.yml).
# All action inputs arrive strictly through INPUT_* environment variables.
#
# Helper test mode:
#   packaging/scripts/run-action.sh --verify-checksum <SHA256SUMS.txt> <archive_path>

die() {
  echo "ERROR: $*" >&2
  exit 1
}

log() {
  echo "==> $*" >&2
}

validate_bool() {
  local name="$1"
  local val="$2"
  case "$val" in
    true|false) ;;
    *) die "input '${name}' must be 'true' or 'false', got '${val}'." ;;
  esac
}

validate_inputs() {
  [[ -n "$INPUT_PROJECT" ]] || die "input 'project' must not be empty."
  [[ -d "$INPUT_PROJECT" ]] || die "project directory does not exist: '${INPUT_PROJECT}'."

  validate_bool "cut-sheet" "$INPUT_CUT_SHEET"
  validate_bool "manifest" "$INPUT_MANIFEST"
  validate_bool "verify-cues" "$INPUT_VERIFY_CUES"
  validate_bool "strict-validate" "$INPUT_STRICT_VALIDATE"
  validate_bool "upload-artifact" "$INPUT_UPLOAD_ARTIFACT"

  case "$INPUT_CODEC" in
    h264|hevc10|prores4444) ;;
    *) die "input 'codec' must be h264, hevc10, or prores4444, got '${INPUT_CODEC}'." ;;
  esac

  case "$INPUT_PRESET_SIZE" in
    1080p|4k) ;;
    *)
      if [[ ! "$INPUT_PRESET_SIZE" =~ ^[1-9][0-9]*x[1-9][0-9]*$ ]]; then
        die "input 'preset-size' must be 1080p, 4k, or WxH (e.g. 1920x1080), got '${INPUT_PRESET_SIZE}'."
      fi
      ;;
  esac

  if [[ ! "$INPUT_TAPS" =~ ^[1-9][0-9]*$ || ${#INPUT_TAPS} -gt 3 ]] || (( INPUT_TAPS > 256 )); then
    die "input 'taps' must be an integer between 1 and 256, got '${INPUT_TAPS}'."
  fi

  if [[ -n "$INPUT_FRAMES" ]]; then
    if [[ "$INPUT_FRAMES" == ".." || "$INPUT_FRAMES" == "..=" || ! "$INPUT_FRAMES" =~ ^([0-9]+)?\.\.(=?[0-9]+)?$ ]]; then
      die "input 'frames' must be a valid frame range like 0..60 or 0..=59, got '${INPUT_FRAMES}'."
    fi
  fi

  if [[ -n "$INPUT_RETENTION_DAYS" && ! "$INPUT_RETENTION_DAYS" =~ ^[1-9][0-9]*$ ]]; then
    die "input 'retention-days' must be a positive integer, got '${INPUT_RETENTION_DAYS}'."
  fi

  if [[ -n "$INPUT_DELIVER_SPEC" && ! -f "$INPUT_DELIVER_SPEC" ]]; then
    die "deliver-spec file does not exist: '${INPUT_DELIVER_SPEC}'."
  fi

  if [[ -z "$INPUT_DOLLY_BIN" ]]; then
    if [[ -z "$INPUT_VERSION" || "$INPUT_VERSION" == "latest" ]]; then
      die "input 'version' must be a pinned release tag (e.g. v0.6.0); floating 'latest' is forbidden."
    fi
    if [[ ! "$INPUT_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$ ]]; then
      die "input 'version' must be a SemVer tag starting with 'v' (e.g. v0.6.0), got '${INPUT_VERSION}'."
    fi
    if [[ ! "$INPUT_REPOSITORY" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || [[ "$INPUT_REPOSITORY" == *".."* ]]; then
      die "input 'repository' must be 'owner/repo', got '${INPUT_REPOSITORY}'."
    fi
  fi
}

# Verify a single archive against a SHA256SUMS.txt file using strict literal filename matching.
verify_archive_checksum() {
  local checksums_file="$1"
  local archive_dir="$2"
  local archive_name="$3"

  [[ -f "$checksums_file" ]] || die "checksum file not found: '${checksums_file}'."
  [[ -f "${archive_dir}/${archive_name}" ]] || die "archive not found: '${archive_dir}/${archive_name}'."

  local expected_line
  if ! expected_line="$(awk -v target="$archive_name" '
    NF >= 2 {
      hash = $1
      fname = $2
      sub(/^\*/, "", fname)
      if (fname == target) {
        count++
        print hash "  " target
      }
    }
    END { if (count != 1) exit 1 }
  ' "$checksums_file")"; then
    die "SHA256SUMS.txt must contain exactly one literal entry for '${archive_name}'."
  fi

  local expected_hash="${expected_line%% *}"
  if [[ ! "$expected_hash" =~ ^[0-9a-fA-F]{64}$ ]]; then
    die "invalid SHA-256 digest in SHA256SUMS.txt for '${archive_name}'."
  fi

  local sum_tmp
  sum_tmp="$(mktemp)"
  printf '%s\n' "$expected_line" > "$sum_tmp"

  local rc=0
  if command -v sha256sum >/dev/null 2>&1; then
    (cd "$archive_dir" && sha256sum -c --strict "$sum_tmp") >&2 || rc=$?
  elif command -v shasum >/dev/null 2>&1; then
    (cd "$archive_dir" && shasum -a 256 -c "$sum_tmp") >&2 || rc=$?
  else
    rm -f "$sum_tmp"
    die "neither sha256sum nor shasum is installed; refusing unverified archive."
  fi
  rm -f "$sum_tmp"

  if [[ "$rc" -ne 0 ]]; then
    die "SHA-256 checksum verification failed for '${archive_name}'."
  fi
}

check_tar_safe_paths() {
  local archive_path="$1"
  local listing
  listing="$(tar -tzf "$archive_path")" || die "failed to inspect tarball '${archive_path}'."
  local entry
  while IFS= read -r entry; do
    if [[ "$entry" == /* || "$entry" == ".." || "$entry" == "../"* || "$entry" == *"/.." || "$entry" == *"/../"* ]]; then
      die "refusing archive with unsafe path entry: '${entry}'."
    fi
  done <<< "$listing"
}

detect_linux_platform() {
  local host_os="${DOLLY_ACTION_TEST_OS:-$(uname -s)}"
  local host_arch="${DOLLY_ACTION_TEST_ARCH:-$(uname -m)}"

  case "$host_os" in
    Linux)
      case "$host_arch" in
        x86_64|amd64) echo "linux-x86_64" ;;
        aarch64|arm64) echo "linux-aarch64" ;;
        *) die "unsupported Linux architecture '${host_arch}' (supported: x86_64, aarch64; or set dolly-bin)." ;;
      esac
      ;;
    *)
      die "unsupported OS '${host_os}' for automatic release download (supported: Linux x86_64/aarch64; pass 'dolly-bin' on macOS or custom runners)."
      ;;
  esac
}

ensure_linux_runtime_deps() {
  local host_os="${DOLLY_ACTION_TEST_OS:-$(uname -s)}"
  if [[ "$host_os" != "Linux" ]]; then
    return 0
  fi

  export LIBGL_ALWAYS_SOFTWARE="${LIBGL_ALWAYS_SOFTWARE:-1}"
  export EGL_PLATFORM="${EGL_PLATFORM:-surfaceless}"

  local missing=0
  if ! command -v ffmpeg >/dev/null 2>&1 || ! command -v ffprobe >/dev/null 2>&1; then
    missing=1
  fi
  if [[ "$missing" -eq 0 ]] && command -v ldconfig >/dev/null 2>&1; then
    local ld_cache
    ld_cache="$(ldconfig -p 2>/dev/null || true)"
    for lib in libEGL.so.1 libGLESv2.so.2 libpng16.so.16; do
      if [[ "$ld_cache" != *"$lib"* ]]; then
        missing=1
        break
      fi
    done
  fi
  if [[ "$missing" -eq 0 ]]; then
    local has_dri=0
    for d in /usr/lib/x86_64-linux-gnu/dri /usr/lib/aarch64-linux-gnu/dri /usr/lib64/dri /usr/lib/dri; do
      if [[ -e "${d}/swrast_dri.so" || -e "${d}/llvmpipe_dri.so" || -e "${d}/libdril_dri.so" ]]; then
        has_dri=1
        break
      fi
    done
    if [[ "$has_dri" -eq 0 ]]; then
      missing=1
    fi
  fi

  if [[ "$missing" -eq 0 ]]; then
    return 0
  fi

  if ! command -v apt-get >/dev/null 2>&1; then
    log "Linux runtime dependencies appear incomplete and apt-get is unavailable; continuing to dolly doctor."
    return 0
  fi

  local -a sudo_cmd=()
  if [[ "$(id -u)" -ne 0 ]]; then
    if command -v sudo >/dev/null 2>&1 && sudo -n true >/dev/null 2>&1; then
      sudo_cmd=(sudo)
    else
      log "Linux runtime dependencies appear incomplete and passwordless sudo is unavailable; continuing to dolly doctor."
      return 0
    fi
  fi

  log "Installing missing Linux headless runtime dependencies via apt-get"
  "${sudo_cmd[@]}" apt-get update -qq
  local libpng_pkg="libpng16-16t64"
  if ! apt-cache show "$libpng_pkg" >/dev/null 2>&1; then
    libpng_pkg="libpng16-16"
  fi
  "${sudo_cmd[@]}" env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    libegl1 libgles2 libgl1-mesa-dri "$libpng_pkg" ffmpeg
}

download_and_verify_dolly() {
  local work_dir="$1"
  local platform
  platform="$(detect_linux_platform)"

  command -v curl >/dev/null 2>&1 || die "curl is required to download Dolly releases."
  command -v tar >/dev/null 2>&1 || die "tar is required to extract Dolly releases."

  local archive_name="dolly-${INPUT_VERSION}-${platform}.tar.gz"
  local base_url="https://github.com/${INPUT_REPOSITORY}/releases/download/${INPUT_VERSION}"
  local archive_path="${work_dir}/${archive_name}"
  local sums_path="${work_dir}/SHA256SUMS.txt"

  log "Downloading ${archive_name} and SHA256SUMS.txt from ${INPUT_REPOSITORY}@${INPUT_VERSION}"
  curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --retry-delay 2 --retry-connrefused \
    -o "$sums_path" "${base_url}/SHA256SUMS.txt"
  curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --retry-delay 2 --retry-connrefused \
    -o "$archive_path" "${base_url}/${archive_name}"

  log "Verifying SHA-256 checksum before extraction"
  verify_archive_checksum "$sums_path" "$work_dir" "$archive_name"

  check_tar_safe_paths "$archive_path"

  local extract_dir="${work_dir}/extract"
  mkdir -p "$extract_dir"
  tar -C "$extract_dir" -xzf "$archive_path"

  local candidate="${extract_dir}/dolly-${INPUT_VERSION}-${platform}/bin/dolly"
  [[ -x "$candidate" ]] || die "extracted archive did not contain executable '${candidate}'."

  local version_line
  version_line="$("$candidate" --version)" || die "downloaded dolly binary failed --version check."
  local expected_version="${INPUT_VERSION#v}"
  if [[ "$version_line" != "dolly ${expected_version}" ]]; then
    die "downloaded dolly --version mismatch: expected 'dolly ${expected_version}', got '${version_line}'."
  fi

  printf '%s\n' "$candidate"
}

write_github_output() {
  local key="$1"
  local value="$2"
  if [[ -z "${GITHUB_OUTPUT:-}" ]]; then
    return 0
  fi
  if [[ "$value" == *$'\n'* ]]; then
    local delim
    delim="__DOLLY_EOF_$(od -An -tx1 -N12 /dev/urandom 2>/dev/null | tr -d ' \n' || printf '%s_%s' "$$" "${RANDOM}")__"
    while [[ "$value" == *"$delim"* ]]; do
      delim="${delim}_X"
    done
    {
      printf '%s<<%s\n' "$key" "$delim"
      printf '%s\n' "$value"
      printf '%s\n' "$delim"
    } >> "$GITHUB_OUTPUT"
  else
    if [[ "$value" == *$'\r'* ]]; then
      die "output '${key}' contains an unexpected carriage return."
    fi
    printf '%s=%s\n' "$key" "$value" >> "$GITHUB_OUTPUT"
  fi
}

require_nonempty_file() {
  local label="$1"
  local path="$2"
  [[ -n "$path" && -f "$path" && -s "$path" ]] || die "expected ${label} to exist and be non-empty: '${path}'."
}

emit_outputs() {
  write_github_output "video-path" "$OUT_VIDEO_PATH"
  write_github_output "cut-sheet-path" "$OUT_CUT_SHEET_PATH"
  write_github_output "cut-sheet-report-path" "$OUT_CUT_SHEET_REPORT_PATH"
  write_github_output "verify-report-path" "$OUT_VERIFY_REPORT_PATH"
  write_github_output "manifest-path" "$OUT_MANIFEST_PATH"
  write_github_output "doctor-json-path" "$OUT_DOCTOR_JSON_PATH"
  write_github_output "validate-json-path" "$OUT_VALIDATE_JSON_PATH"
  write_github_output "deliver-json-path" "$OUT_DELIVER_JSON_PATH"
  write_github_output "dolly-version" "$OUT_DOLLY_VERSION"

  local artifact_list=""
  local p
  for p in ${ARTIFACT_PATHS[@]+"${ARTIFACT_PATHS[@]}"}; do
    if [[ -n "$p" && -f "$p" && -s "$p" ]]; then
      if [[ -z "$artifact_list" ]]; then
        artifact_list="$p"
      else
        artifact_list+=$'\n'"$p"
      fi
    fi
  done
  write_github_output "artifact-paths" "$artifact_list"
}

check_diagnostic_path() {
  local dest="$1"
  if [[ -L "$dest" || ( -e "$dest" && ! -f "$dest" ) ]]; then
    die "unsafe diagnostic destination: '${dest}'."
  fi
  if [[ "$dest" -ef "$INPUT_PROJECT/stage.json" || ( -n "$INPUT_DELIVER_SPEC" && "$dest" -ef "$INPUT_DELIVER_SPEC" ) ]]; then
    die "diagnostic destination collides with a project input: '${dest}'."
  fi
}

publish_diagnostic() {
  local dest="$1"
  local staged="$WORK_DIR/${dest##*/}"
  if [[ ! -s "$staged" ]]; then
    emit_outputs
    die "Dolly produced no diagnostic JSON for '${dest}'."
  fi
  check_diagnostic_path "$dest"
  mv -f -- "$staged" "$dest"
}

check_deliver_diagnostic_collisions() {
  local project="$1"
  local spec="$2"
  shift 2
  command -v python3 >/dev/null 2>&1 || die "python3 is required to validate deliver spec destinations."
  python3 - "$project" "$spec" "$@" <<'PY'
import json, os, sys

project_root = os.path.realpath(sys.argv[1])
spec_path = sys.argv[2]
diag_paths = [os.path.realpath(os.path.abspath(p)) for p in sys.argv[3:]]
if sys.platform == "darwin":
    diag_norm = [p.lower() for p in diag_paths]
else:
    diag_norm = list(diag_paths)

try:
    with open(spec_path, "r", encoding="utf-8") as fh:
        data = json.load(fh)
except Exception:
    # Let `dolly deliver` report malformed JSON cleanly.
    sys.exit(0)

targets = data.get("targets") if isinstance(data, dict) else None
if not isinstance(targets, list):
    sys.exit(0)

def resolve_dest(raw):
    if not isinstance(raw, str) or not raw:
        return None
    full = raw if os.path.isabs(raw) else os.path.join(project_root, raw)
    return os.path.realpath(os.path.abspath(full))

for t in targets:
    if not isinstance(t, dict):
        continue
    candidates = []
    out_p = resolve_dest(t.get("out"))
    if out_p:
        candidates.append(out_p)
        stem, _ = os.path.splitext(out_p)
        candidates.append(stem + ".verify-cues.json")
        candidates.append(stem + ".audio")
        if t.get("otio"):
            candidates.append(stem + ".otio")
    for key in ("manifest", "poster_out"):
        p = resolve_dest(t.get(key))
        if p:
            candidates.append(p)
    for cand in candidates:
        cn = cand.lower() if sys.platform == "darwin" else cand
        for orig, dn in zip(diag_paths, diag_norm):
            if cn == dn:
                sys.exit(f"deliver target output collides with action diagnostic file: {orig!r}")
PY
}

collect_deliver_outputs() {
  local deliver_json="$1"
  command -v python3 >/dev/null 2>&1 || die "python3 is required to inspect deliver.json outputs."
  python3 - "$deliver_json" <<'PY'
import json, os, sys
from pathlib import Path
from urllib.parse import unquote, urlsplit

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as fh:
    data = json.load(fh)

if not data.get("ok"):
    sys.exit("deliver.json reported ok=false")

targets = data.get("targets") or []
if not targets:
    sys.exit("deliver.json reported zero targets")

seen = set()

def collect(path):
    if any(c in path for c in "\r\n*?[]") or path.startswith("!"):
        sys.exit(f"unsafe artifact path: {path!r}")
    if os.path.islink(path) or not os.path.isfile(path) or os.path.getsize(path) == 0:
        sys.exit(f"deliver artifact missing, empty or linked: {path!r}")
    if path not in seen:
        seen.add(path)
        print(path)

def collect_audio(sidecar):
    with sidecar.open(encoding="utf-8") as fh:
        timeline = json.load(fh)
    audio_dir = sidecar.with_suffix(".audio")
    for track in timeline["tracks"]["children"]:
        if track["kind"] != "Audio":
            continue
        for clip in track["children"]:
            url = urlsplit(clip["media_reference"]["target_url"])
            rel = Path(unquote(url.path, errors="strict"))
            wav = sidecar.parent / rel
            # Only the sibling bounce belongs in the artifact. Preserve its
            # directory layout so the timeline opens after download.
            if (url.scheme or url.netloc or url.query or url.fragment or rel.is_absolute()
                    or ".." in rel.parts or wav.suffix != ".wav"
                    or wav.parent not in (audio_dir, audio_dir / "stems")
                    or audio_dir.is_symlink() or wav.parent.is_symlink()):
                sys.exit(f"unsafe OTIO audio reference: {rel!s}")
            collect(str(wav))

for t in targets:
    if not t.get("ok") or not t.get("out_path"):
        sys.exit(f"deliver target {t.get('id')!r} failed: {t.get('error')}")
    for key in ("out_path", "manifest_path", "poster_out", "report_path", "otio_path"):
        val = t.get(key)
        if val:
            collect(val)
            if key == "otio_path":
                collect_audio(Path(val))
PY
}

main() {
  if [[ "${1:-}" == "--verify-checksum" ]]; then
    [[ $# -eq 3 ]] || die "usage: $0 --verify-checksum <SHA256SUMS.txt> <archive_path>"
    local sums_arg="$2"
    local archive_arg="$3"
    verify_archive_checksum "$sums_arg" "$(dirname "$archive_arg")" "$(basename "$archive_arg")"
    exit 0
  fi

  INPUT_PROJECT="${INPUT_PROJECT:-.}"
  INPUT_VERSION="${INPUT_VERSION:-v0.6.0}"
  INPUT_REPOSITORY="${INPUT_REPOSITORY:-0xBreadguy/dolly}"
  INPUT_DOLLY_BIN="${INPUT_DOLLY_BIN:-}"
  INPUT_OUT="${INPUT_OUT:-}"
  INPUT_PRESET_SIZE="${INPUT_PRESET_SIZE:-1080p}"
  INPUT_TAPS="${INPUT_TAPS:-64}"
  INPUT_CODEC="${INPUT_CODEC:-h264}"
  INPUT_FRAMES="${INPUT_FRAMES:-}"
  INPUT_CUT_SHEET="${INPUT_CUT_SHEET:-true}"
  INPUT_MANIFEST="${INPUT_MANIFEST:-true}"
  INPUT_VERIFY_CUES="${INPUT_VERIFY_CUES:-true}"
  INPUT_STRICT_VALIDATE="${INPUT_STRICT_VALIDATE:-true}"
  INPUT_DELIVER_SPEC="${INPUT_DELIVER_SPEC:-}"
  INPUT_UPLOAD_ARTIFACT="${INPUT_UPLOAD_ARTIFACT:-true}"
  INPUT_ARTIFACT_NAME="${INPUT_ARTIFACT_NAME:-dolly-film}"
  INPUT_RETENTION_DAYS="${INPUT_RETENTION_DAYS:-7}"

  OUT_VIDEO_PATH=""
  OUT_CUT_SHEET_PATH=""
  OUT_CUT_SHEET_REPORT_PATH=""
  OUT_VERIFY_REPORT_PATH=""
  OUT_MANIFEST_PATH=""
  OUT_DOCTOR_JSON_PATH=""
  OUT_VALIDATE_JSON_PATH=""
  OUT_DELIVER_JSON_PATH=""
  OUT_DOLLY_VERSION=""
  ARTIFACT_PATHS=()

  validate_inputs

  INSTALL_DIR="$(mktemp -d)"
  trap 'rm -rf -- "$INSTALL_DIR"' EXIT

  ensure_linux_runtime_deps

  local dolly_bin=""
  if [[ -n "$INPUT_DOLLY_BIN" ]]; then
    [[ -x "$INPUT_DOLLY_BIN" ]] || die "dolly-bin is not an executable file: '${INPUT_DOLLY_BIN}'."
    dolly_bin="$INPUT_DOLLY_BIN"
  else
    dolly_bin="$(download_and_verify_dolly "$INSTALL_DIR")"
  fi

  local version_line
  version_line="$("$dolly_bin" --version)" || die "failed to run '${dolly_bin} --version'."
  if [[ "$version_line" != dolly\ * ]]; then
    die "unexpected output from dolly --version: '${version_line}'."
  fi
  OUT_DOLLY_VERSION="${version_line#dolly }"
  log "Using dolly ${OUT_DOLLY_VERSION} (${dolly_bin})"

  local project_base="${INPUT_PROJECT%/}"
  [[ -n "$project_base" ]] || project_base="/"

  local out_path="$INPUT_OUT"
  if [[ -z "$out_path" ]]; then
    local default_ext="mp4"
    if [[ "$INPUT_CODEC" == "prores4444" ]]; then
      default_ext="mov"
    fi
    if [[ "$project_base" == "/" ]]; then
      out_path="/out/film.${default_ext}"
    else
      out_path="${project_base}/out/film.${default_ext}"
    fi
  fi
  if [[ "$out_path" == */ || -d "$out_path" ]]; then
    die "input 'out' must be a file path, not a directory: '${out_path}'."
  fi

  local out_dir
  out_dir="$(dirname "$out_path")"
  mkdir -p -- "$out_dir"

  [[ ! -L "$out_dir" ]] || die "refusing symlink output directory: '${out_dir}'."
  check_diagnostic_path "$out_dir/doctor.json"
  check_diagnostic_path "$out_dir/validate.json"
  if [[ -n "$INPUT_DELIVER_SPEC" ]]; then
    check_diagnostic_path "$out_dir/deliver.json"
    check_deliver_diagnostic_collisions "$INPUT_PROJECT" "$INPUT_DELIVER_SPEC" "$out_dir/doctor.json" "$out_dir/validate.json" "$out_dir/deliver.json" || {
      emit_outputs
      die "deliver spec output collides with an Action diagnostic JSON path."
    }
  fi

  # Keep staged JSON on the destination filesystem for atomic rename.
  WORK_DIR="$(mktemp -d "${out_dir}/.dolly-action.XXXXXXXX")"
  trap 'rm -rf -- "$INSTALL_DIR" "$WORK_DIR"' EXIT

  # 1. Environment readiness check
  local doctor_json="${out_dir}/doctor.json"
  log "Running dolly doctor --json -> ${doctor_json}"
  local doctor_rc=0
  "$dolly_bin" doctor --json > "$WORK_DIR/doctor.json" || doctor_rc=$?
  publish_diagnostic "$doctor_json"
  OUT_DOCTOR_JSON_PATH="$doctor_json"
  ARTIFACT_PATHS+=("$doctor_json")
  if [[ "$doctor_rc" -ne 0 ]]; then
    [[ -f "$doctor_json" ]] && cat "$doctor_json" >&2
    emit_outputs
    die "dolly doctor failed (exit ${doctor_rc})."
  fi

  # 2. Project validation (fail closed before rendering)
  local validate_json="${out_dir}/validate.json"
  local -a validate_args=(validate "$INPUT_PROJECT" --json)
  if [[ "$INPUT_STRICT_VALIDATE" == "true" ]]; then
    validate_args+=(--strict)
  fi
  log "Running dolly ${validate_args[*]} -> ${validate_json}"
  local validate_rc=0
  "$dolly_bin" "${validate_args[@]}" > "$WORK_DIR/validate.json" || validate_rc=$?
  publish_diagnostic "$validate_json"
  OUT_VALIDATE_JSON_PATH="$validate_json"
  ARTIFACT_PATHS+=("$validate_json")
  if [[ "$validate_rc" -ne 0 ]]; then
    [[ -f "$validate_json" ]] && cat "$validate_json" >&2
    emit_outputs
    die "dolly validate failed (exit ${validate_rc}); aborting before render."
  fi

  # 3. Render or Deliver
  if [[ -n "$INPUT_DELIVER_SPEC" ]]; then
    local deliver_json="${out_dir}/deliver.json"
    log "Running dolly deliver (spec=${INPUT_DELIVER_SPEC}) -> ${deliver_json}"
    local deliver_rc=0
    "$dolly_bin" deliver "$INPUT_PROJECT" --spec "$INPUT_DELIVER_SPEC" --json > "$WORK_DIR/deliver.json" || deliver_rc=$?
    publish_diagnostic "$deliver_json"
    OUT_DELIVER_JSON_PATH="$deliver_json"
    ARTIFACT_PATHS+=("$deliver_json")
    if [[ "$deliver_rc" -ne 0 ]]; then
      [[ -f "$deliver_json" ]] && cat "$deliver_json" >&2
      emit_outputs
      die "dolly deliver failed (exit ${deliver_rc})."
    fi

    local deliver_files
    deliver_files="$(collect_deliver_outputs "$deliver_json")" || {
      emit_outputs
      die "deliver.json output verification failed."
    }
    local target_file
    while IFS= read -r target_file; do
      [[ -n "$target_file" ]] && ARTIFACT_PATHS+=("$target_file")
    done <<< "$deliver_files"
  else
    local -a render_args=(render "$INPUT_PROJECT" --out "$out_path" --taps "$INPUT_TAPS" --codec "$INPUT_CODEC")
    case "$INPUT_PRESET_SIZE" in
      1080p) render_args+=(--1080p) ;;
      4k)    render_args+=(--4k) ;;
      *)     render_args+=(--size "$INPUT_PRESET_SIZE") ;;
    esac
    if [[ -n "$INPUT_FRAMES" ]]; then
      render_args+=(--frames "$INPUT_FRAMES")
    fi

    local manifest_path=""
    if [[ "$INPUT_MANIFEST" == "true" ]]; then
      manifest_path="${out_dir}/manifest.json"
      render_args+=(--manifest "$manifest_path")
    fi

    local verify_report_path=""
    if [[ "$INPUT_VERIFY_CUES" == "true" ]]; then
      verify_report_path="${out_dir}/verify-cues.json"
      render_args+=(--verify-cues)
    else
      render_args+=(--no-verify-cues)
    fi

    log "Running dolly render -> ${out_path}"
    local render_rc=0
    "$dolly_bin" "${render_args[@]}" || render_rc=$?
    if [[ "$render_rc" -ne 0 ]]; then
      if [[ -n "$verify_report_path" && -s "$verify_report_path" ]]; then
        OUT_VERIFY_REPORT_PATH="$verify_report_path"
        ARTIFACT_PATHS+=("$verify_report_path")
      fi
      emit_outputs
      die "dolly render failed (exit ${render_rc})."
    fi

    require_nonempty_file "rendered video" "$out_path"
    OUT_VIDEO_PATH="$out_path"
    ARTIFACT_PATHS+=("$out_path")

    if [[ -n "$manifest_path" ]]; then
      require_nonempty_file "manifest.json" "$manifest_path"
      OUT_MANIFEST_PATH="$manifest_path"
      ARTIFACT_PATHS+=("$manifest_path")
    fi

    if [[ -n "$verify_report_path" ]]; then
      require_nonempty_file "verify-cues.json" "$verify_report_path"
      OUT_VERIFY_REPORT_PATH="$verify_report_path"
      ARTIFACT_PATHS+=("$verify_report_path")
    fi
  fi

  # Optional GPU cut sheet (rendered via a separate dolly render --cut-sheet pass).
  if [[ "$INPUT_CUT_SHEET" == "true" ]]; then
    local cut_sheet_png="${out_dir}/cut-sheet.png"
    local cut_sheet_json="${out_dir}/cut-sheet.json"
    local -a cs_args=(render "$INPUT_PROJECT" --cut-sheet "$cut_sheet_png" --cut-sheet-report "$cut_sheet_json")
    if [[ -z "$INPUT_DELIVER_SPEC" ]]; then
      cs_args+=(--taps "$INPUT_TAPS")
    fi
    log "Rendering GPU cut sheet -> ${cut_sheet_png}"
    local cs_rc=0
    "$dolly_bin" "${cs_args[@]}" || cs_rc=$?
    if [[ "$cs_rc" -ne 0 ]]; then
      emit_outputs
      die "dolly render --cut-sheet failed (exit ${cs_rc})."
    fi
    require_nonempty_file "cut-sheet.png" "$cut_sheet_png"
    require_nonempty_file "cut-sheet.json" "$cut_sheet_json"
    OUT_CUT_SHEET_PATH="$cut_sheet_png"
    OUT_CUT_SHEET_REPORT_PATH="$cut_sheet_json"
    ARTIFACT_PATHS+=("$cut_sheet_png" "$cut_sheet_json")
  fi

  # 4. Emit verified outputs to GITHUB_OUTPUT
  emit_outputs
  log "Done."
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
