#!/usr/bin/env bash
set -euo pipefail

# End-to-end local verification suite for action.yml and packaging/scripts/run-action.sh.
#
# Usage:
#   bash packaging/scripts/test-action.sh [path/to/dolly]

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ACTION_YML="${REPO_ROOT}/action.yml"
RUN_ACTION="${REPO_ROOT}/packaging/scripts/run-action.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

pass() {
  echo "PASS: $*"
}

resolve_dolly_bin() {
  if [[ -n "${1:-}" ]]; then
    [[ -x "$1" ]] || fail "supplied dolly binary is not executable: '$1'"
    echo "$1"
    return 0
  fi
  if [[ -x "${REPO_ROOT}/zig-out/bin/dolly" ]]; then
    echo "${REPO_ROOT}/zig-out/bin/dolly"
    return 0
  fi
  if command -v dolly >/dev/null 2>&1; then
    command -v dolly
    return 0
  fi
  fail "no dolly binary found (build with 'zig build -Doptimize=ReleaseFast' or pass a path)."
}

DOLLY_BIN="$(resolve_dolly_bin "${1:-${DOLLY_TEST_BIN:-}}")"
echo "==> Testing Dolly GitHub Action with dolly binary: ${DOLLY_BIN}"
"$DOLLY_BIN" --version

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

# ---------------------------------------------------------------------------
# 1. Shell syntax & executable bit checks
# ---------------------------------------------------------------------------
bash -n "$RUN_ACTION"
bash -n "${REPO_ROOT}/packaging/scripts/test-action.sh"
[[ -x "$RUN_ACTION" ]] || fail "packaging/scripts/run-action.sh must be executable (0755)"
pass "bash -n and executable permissions"

# ---------------------------------------------------------------------------
# 2. action.yml YAML parse + security/contract checks
# ---------------------------------------------------------------------------
if command -v ruby >/dev/null 2>&1; then
  ruby -ryaml -e 'doc = YAML.safe_load(File.read(ARGV[0])); raise "not a mapping" unless doc.is_a?(Hash)' "$ACTION_YML"
fi
python3 - "$ACTION_YML" "${REPO_ROOT}/.github/workflows/ci.yml" "${REPO_ROOT}/build.zig.zon" <<'PY'
import re
import sys
from pathlib import Path

action_path = Path(sys.argv[1])
ci_path = Path(sys.argv[2])
zon_path = Path(sys.argv[3])

text = action_path.read_text(encoding="utf-8")
ci_text = ci_path.read_text(encoding="utf-8")
zon_text = zon_path.read_text(encoding="utf-8")

# Full YAML parse when PyYAML is available; strict structural parse always.
try:
    import yaml  # type: ignore
except ImportError:
    yaml = None

expected_inputs = {
    "project",
    "version",
    "repository",
    "dolly-bin",
    "out",
    "preset-size",
    "taps",
    "codec",
    "frames",
    "cut-sheet",
    "manifest",
    "verify-cues",
    "strict-validate",
    "deliver-spec",
    "upload-artifact",
    "artifact-name",
    "retention-days",
}
expected_outputs = {
    "video-path",
    "cut-sheet-path",
    "cut-sheet-report-path",
    "verify-report-path",
    "manifest-path",
    "doctor-json-path",
    "validate-json-path",
    "deliver-json-path",
    "dolly-version",
}

if yaml is not None:
    doc = yaml.safe_load(text)
    assert isinstance(doc, dict), "action.yml top-level must be a mapping"
    assert doc.get("runs", {}).get("using") == "composite", "action must be a composite action"
    actual_inputs = set((doc.get("inputs") or {}).keys())
    actual_outputs = set((doc.get("outputs") or {}).keys())
    assert actual_inputs == expected_inputs, f"inputs mismatch: {actual_inputs ^ expected_inputs}"
    assert actual_outputs == expected_outputs, f"outputs mismatch: {actual_outputs ^ expected_outputs}"
    default_ver = doc["inputs"]["version"].get("default")
    assert default_ver and default_ver != "latest", f"version default must be pinned, got {default_ver!r}"
    for step in doc["runs"]["steps"]:
        run_cmd = step.get("run", "")
        assert "${{ inputs." not in run_cmd, f"inline input interpolation forbidden in run: {run_cmd!r}"
else:
    # Stdlib structural fallback: verify indentation, keys, no tabs, and expected sections.
    assert "\t" not in text, "action.yml must not contain tab characters"
    assert re.search(r"^runs:\n  using:\s*'composite'$", text, re.MULTILINE), "must use composite runs"
    inputs_block = re.search(r"^inputs:\n(.*?)(?=^outputs:)", text, re.MULTILINE | re.DOTALL)
    outputs_block = re.search(r"^outputs:\n(.*?)(?=^runs:)", text, re.MULTILINE | re.DOTALL)
    assert inputs_block and outputs_block, "missing inputs: or outputs: section"
    actual_inputs = set(re.findall(r"^  ([a-z0-9-]+):$", inputs_block.group(1), re.MULTILINE))
    actual_outputs = set(re.findall(r"^  ([a-z0-9-]+):$", outputs_block.group(1), re.MULTILINE))
    assert actual_inputs == expected_inputs, f"inputs mismatch: {actual_inputs ^ expected_inputs}"
    assert actual_outputs == expected_outputs, f"outputs mismatch: {actual_outputs ^ expected_outputs}"
    for line in text.splitlines():
        if re.match(r"^\s*run:", line):
            assert "${{ inputs." not in line, f"inline input interpolation forbidden in run: {line!r}"

# Never interpolate ${{ inputs.* }} in run: anywhere in action.yml
assert not re.search(r"^\s*run:.*\$\{\{\s*inputs\.", text, re.MULTILINE), "found ${{ inputs.* }} in run:"

# Version default must match build.zig.zon and never be 'latest'
zon_ver_m = re.search(r'^\s*\.version\s*=\s*"([^"]+)"', zon_text, re.MULTILINE)
assert zon_ver_m, "could not read .version from build.zig.zon"
expected_tag = f"v{zon_ver_m.group(1)}"
ver_block = re.search(r"^  version:\n(.*?)(?=^  [a-z0-9-]+:|^outputs:)", text, re.MULTILINE | re.DOTALL)
assert ver_block, "missing version input block"
ver_def_m = re.search(r"default:\s*['\"]?([^'\"\n]+)['\"]?", ver_block.group(1))
assert ver_def_m and ver_def_m.group(1) == expected_tag, (
    f"action.yml version default {ver_def_m.group(1) if ver_def_m else None!r} != {expected_tag!r}"
)

# actions/upload-artifact SHA must exactly match .github/workflows/ci.yml
ci_sha_m = re.search(r"uses:\s*actions/upload-artifact@([0-9a-f]{40})", ci_text)
act_sha_m = re.search(r"uses:\s*actions/upload-artifact@([0-9a-f]{40})", text)
assert ci_sha_m and act_sha_m, "actions/upload-artifact must be pinned to a 40-char SHA"
assert ci_sha_m.group(1) == act_sha_m.group(1), (
    f"upload-artifact SHA mismatch: action.yml={act_sha_m.group(1)} vs ci.yml={ci_sha_m.group(1)}"
)

# Every input must be mapped into env: INPUT_*
for inp in expected_inputs:
    env_key = "INPUT_" + inp.upper().replace("-", "_")
    assert re.search(rf"^\s+{env_key}:\s+\$\{{\{{\s*inputs\.{re.escape(inp)}\s*\}}\}}$", text, re.MULTILINE), (
        f"missing env mapping {env_key} for input {inp}"
    )

print(f"action.yml validated (pyyaml={'yes' if yaml else 'no'}, tag={expected_tag}, upload-artifact={act_sha_m.group(1)[:12]})")
PY
pass "action.yml schema, pin, and injection-safety checks"

# ---------------------------------------------------------------------------
# 3. Checksum verification helper tests (valid, mismatch, missing, regex-dot, duplicate)
# ---------------------------------------------------------------------------
SUM_DIR="${WORK_DIR}/checksums"
mkdir -p "$SUM_DIR"
ARCHIVE_FILE="${SUM_DIR}/dolly-v0.6.0-linux-x86_64.tar.gz"
printf 'deterministic-dolly-archive-bytes\n' > "$ARCHIVE_FILE"

if command -v sha256sum >/dev/null 2>&1; then
  GOOD_HASH="$(sha256sum "$ARCHIVE_FILE" | awk '{print $1}')"
else
  GOOD_HASH="$(shasum -a 256 "$ARCHIVE_FILE" | awk '{print $1}')"
fi

# 3a. Valid checksum (with unrelated neighbor entries and binary-mode '*' prefix)
cat > "${SUM_DIR}/SHA256SUMS.good.txt" <<EOF
0000000000000000000000000000000000000000000000000000000000000000  dolly-v0.6.0-linux-aarch64.tar.gz
${GOOD_HASH}  dolly-v0.6.0-linux-x86_64.tar.gz
EOF
"$RUN_ACTION" --verify-checksum "${SUM_DIR}/SHA256SUMS.good.txt" "$ARCHIVE_FILE"

cat > "${SUM_DIR}/SHA256SUMS.star.txt" <<EOF
${GOOD_HASH} *dolly-v0.6.0-linux-x86_64.tar.gz
EOF
"$RUN_ACTION" --verify-checksum "${SUM_DIR}/SHA256SUMS.star.txt" "$ARCHIVE_FILE"

# 3b. Bad checksum must fail
cat > "${SUM_DIR}/SHA256SUMS.bad.txt" <<EOF
ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff  dolly-v0.6.0-linux-x86_64.tar.gz
EOF
if "$RUN_ACTION" --verify-checksum "${SUM_DIR}/SHA256SUMS.bad.txt" "$ARCHIVE_FILE" 2>/dev/null; then
  fail "checksum mismatch was unexpectedly accepted"
fi

# 3c. Regex-dot filename spoofing must fail (dots are literal, not wildcards)
cat > "${SUM_DIR}/SHA256SUMS.regex.txt" <<EOF
${GOOD_HASH}  dolly-v0X6X0-linux-x86_64.tar.gz
EOF
if "$RUN_ACTION" --verify-checksum "${SUM_DIR}/SHA256SUMS.regex.txt" "$ARCHIVE_FILE" 2>/dev/null; then
  fail "regex-dot spoofed filename was unexpectedly accepted"
fi

# 3d. Duplicate entries must fail
cat > "${SUM_DIR}/SHA256SUMS.dup.txt" <<EOF
${GOOD_HASH}  dolly-v0.6.0-linux-x86_64.tar.gz
${GOOD_HASH}  dolly-v0.6.0-linux-x86_64.tar.gz
EOF
if "$RUN_ACTION" --verify-checksum "${SUM_DIR}/SHA256SUMS.dup.txt" "$ARCHIVE_FILE" 2>/dev/null; then
  fail "duplicate checksum entry was unexpectedly accepted"
fi
pass "checksum verification (valid, binary-mode, mismatch refusal, literal match, duplicate refusal)"

# ---------------------------------------------------------------------------
# 4. Input guards (floating 'latest', unsupported OS, bad codec)
# ---------------------------------------------------------------------------
GUARD_STAGE="${WORK_DIR}/guard-stage"
mkdir -p "$GUARD_STAGE"

if INPUT_PROJECT="$GUARD_STAGE" INPUT_VERSION="latest" INPUT_DOLLY_BIN="" "$RUN_ACTION" 2>/dev/null; then
  fail "floating version 'latest' was unexpectedly accepted"
fi

if DOLLY_ACTION_TEST_OS="MINGW64_NT-10.0" INPUT_PROJECT="$GUARD_STAGE" INPUT_VERSION="v0.6.0" INPUT_DOLLY_BIN="" "$RUN_ACTION" 2>/dev/null; then
  fail "unsupported OS without dolly-bin was unexpectedly accepted"
fi

if INPUT_PROJECT="$GUARD_STAGE" INPUT_DOLLY_BIN="$DOLLY_BIN" INPUT_CODEC="vp9" "$RUN_ACTION" 2>/dev/null; then
  fail "invalid codec 'vp9' was unexpectedly accepted"
fi
if INPUT_PROJECT="$GUARD_STAGE" INPUT_DOLLY_BIN="$DOLLY_BIN" INPUT_TAPS="08" "$RUN_ACTION" 2>"$WORK_DIR/taps.log"; then
  fail "taps=08 was unexpectedly accepted"
fi
grep -q "input 'taps'" "$WORK_DIR/taps.log" || fail "taps=08 did not fail at input validation"
pass "input validation and platform guards"

# ---------------------------------------------------------------------------
# 5. End-to-end single-render test with spaces & shell metacharacters in paths
# ---------------------------------------------------------------------------
SENTINEL="${WORK_DIR}/injection-sentinel"
# Intentionally contains spaces, single quote, and command-substitution syntax (must remain literal!).
TRICKY_DIR="${WORK_DIR}/stage with spaces & 'quotes' \$(touch ${SENTINEL})"
"$DOLLY_BIN" init "$TRICKY_DIR" --scored --duration 2 --fps 24 >/dev/null

TRICKY_OUT_DIR="${WORK_DIR}/out with spaces 'quotes'"
TRICKY_OUT_VIDEO="${TRICKY_OUT_DIR}/review film.mp4"
GH_OUTPUT_1="${WORK_DIR}/github_output_single.txt"
: > "$GH_OUTPUT_1"

env \
  INPUT_PROJECT="$TRICKY_DIR" \
  INPUT_DOLLY_BIN="$DOLLY_BIN" \
  INPUT_OUT="$TRICKY_OUT_VIDEO" \
  INPUT_PRESET_SIZE="640x360" \
  INPUT_TAPS="8" \
  INPUT_CODEC="h264" \
  INPUT_FRAMES="" \
  INPUT_CUT_SHEET="true" \
  INPUT_MANIFEST="true" \
  INPUT_VERIFY_CUES="true" \
  INPUT_STRICT_VALIDATE="true" \
  INPUT_DELIVER_SPEC="" \
  INPUT_UPLOAD_ARTIFACT="true" \
  INPUT_ARTIFACT_NAME="dolly film 'quoted' \$(touch ${SENTINEL})" \
  INPUT_RETENTION_DAYS="7" \
  GITHUB_OUTPUT="$GH_OUTPUT_1" \
  "$RUN_ACTION"

[[ ! -e "$SENTINEL" ]] || fail "command injection occurred: sentinel file was created!"

python3 - "$GH_OUTPUT_1" "$TRICKY_OUT_DIR" "$TRICKY_OUT_VIDEO" <<'PY'
import json
import os
import sys

gh_out_path, out_dir, expected_video = sys.argv[1:4]
lines = open(gh_out_path, "r", encoding="utf-8").read().splitlines()

outputs = {}
i = 0
while i < len(lines):
    line = lines[i]
    if "<<" in line:
        key, delim = line.split("<<", 1)
        i += 1
        buf = []
        while i < len(lines) and lines[i] != delim:
            buf.append(lines[i])
            i += 1
        assert i < len(lines) and lines[i] == delim, f"unterminated heredoc for {key}"
        outputs[key] = "\n".join(buf)
    else:
        key, val = line.split("=", 1)
        outputs[key] = val
    i += 1

expected_files = {
    "video-path": expected_video,
    "cut-sheet-path": os.path.join(out_dir, "cut-sheet.png"),
    "cut-sheet-report-path": os.path.join(out_dir, "cut-sheet.json"),
    "verify-report-path": os.path.join(out_dir, "verify-cues.json"),
    "manifest-path": os.path.join(out_dir, "manifest.json"),
    "doctor-json-path": os.path.join(out_dir, "doctor.json"),
    "validate-json-path": os.path.join(out_dir, "validate.json"),
}

for key, path in expected_files.items():
    assert outputs.get(key) == path, f"output {key}: expected {path!r}, got {outputs.get(key)!r}"
    assert os.path.isfile(path) and os.path.getsize(path) > 0, f"missing or empty output file for {key}: {path}"

assert outputs.get("deliver-json-path") == "", f"deliver-json-path should be empty, got {outputs.get('deliver-json-path')!r}"
assert outputs.get("dolly-version"), "dolly-version output must be non-empty"

# Validate JSON payloads are well-formed and report success
for key in ("doctor-json-path", "validate-json-path", "verify-report-path", "manifest-path", "cut-sheet-report-path"):
    with open(outputs[key], "r", encoding="utf-8") as fh:
        payload = json.load(fh)
    if key in ("doctor-json-path", "validate-json-path", "verify-report-path"):
        assert payload.get("ok") is True, f"{key} reported ok != True: {payload}"

artifact_lines = set(outputs.get("artifact-paths", "").splitlines())
for path in expected_files.values():
    assert path in artifact_lines, f"artifact-paths missing {path!r}"
PY
pass "end-to-end single render (spaces/quotes safe, all 7 artifacts + GITHUB_OUTPUT verified)"

# ---------------------------------------------------------------------------
# 6. Strict validation failure must stop before rendering
# ---------------------------------------------------------------------------
WARN_STAGE="${WORK_DIR}/warn-stage"
"$DOLLY_BIN" init "$WARN_STAGE" --duration 6 --fps 24 >/dev/null
# Shortening duration below existing keyframes triggers a keyframes_past_end warning.
"$DOLLY_BIN" meta "$WARN_STAGE" --duration 2 >/dev/null

WARN_OUT="${WORK_DIR}/warn-out/must-not-render.mp4"
GH_OUTPUT_2="${WORK_DIR}/github_output_strict_fail.txt"
: > "$GH_OUTPUT_2"

strict_rc=0
env \
  INPUT_PROJECT="$WARN_STAGE" \
  INPUT_DOLLY_BIN="$DOLLY_BIN" \
  INPUT_OUT="$WARN_OUT" \
  INPUT_PRESET_SIZE="640x360" \
  INPUT_TAPS="8" \
  INPUT_CODEC="h264" \
  INPUT_CUT_SHEET="false" \
  INPUT_MANIFEST="true" \
  INPUT_VERIFY_CUES="false" \
  INPUT_STRICT_VALIDATE="true" \
  GITHUB_OUTPUT="$GH_OUTPUT_2" \
  "$RUN_ACTION" 2>/dev/null || strict_rc=$?

[[ "$strict_rc" -ne 0 ]] || fail "strict-validate=true should fail when warnings are present"
[[ ! -e "$WARN_OUT" ]] || fail "render ran despite strict validation failure"
[[ -s "${WORK_DIR}/warn-out/validate.json" ]] || fail "validate.json was not written on strict validation failure"

python3 - "${WORK_DIR}/warn-out/validate.json" "$GH_OUTPUT_2" <<'PY'
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    data = json.load(fh)
assert data.get("ok") is False, f"expected ok=false, got {data}"
assert data.get("warnings", 0) >= 1, f"expected at least 1 warning, got {data}"

gh = open(sys.argv[2], "r", encoding="utf-8").read()
assert "validate-json-path=" in gh, "validate-json-path should still be emitted on validation failure"
assert "doctor-json-path=" in gh, "doctor-json-path should still be emitted on validation failure"
PY
pass "strict validation failure aborts before render and preserves validate.json"

# ---------------------------------------------------------------------------
# 7. End-to-end deliver-spec mode
# ---------------------------------------------------------------------------
DELIVER_STAGE="${WORK_DIR}/deliver-stage"
"$DOLLY_BIN" init "$DELIVER_STAGE" --scored --duration 2 --fps 24 >/dev/null
DELIVER_SPEC="${WORK_DIR}/deliverables.json"
cat > "$DELIVER_SPEC" <<'JSON'
{
  "targets": [
    {
      "id": "preview",
      "out": "out/preview 640.mp4",
      "otio": true,
      "size": "640x360",
      "codec": "h264",
      "dof_taps": 8,
      "frames": "0..12",
      "verify_cues": false,
      "manifest": "out/preview-640.manifest.json"
    }
  ]
}
JSON

mkdir -p "$DELIVER_STAGE/out"
COLLISION="$DELIVER_STAGE/out/deliver.json"
cp "$DELIVER_SPEC" "$COLLISION"
if INPUT_PROJECT="$DELIVER_STAGE" INPUT_DOLLY_BIN="$DOLLY_BIN" INPUT_DELIVER_SPEC="$COLLISION" "$RUN_ACTION" 2>"$WORK_DIR/spec.log"; then
  fail "deliver-spec collision with deliver.json was unexpectedly accepted"
fi
cmp "$DELIVER_SPEC" "$COLLISION" || fail "deliver-spec was modified"
grep -q "collides" "$WORK_DIR/spec.log" || fail "spec collision guard did not run"
cp "$DELIVER_STAGE/stage.json" "$WORK_DIR/original-stage.json"
ln -s "$DELIVER_STAGE/stage.json" "$DELIVER_STAGE/out/doctor.json"
if INPUT_PROJECT="$DELIVER_STAGE" INPUT_DOLLY_BIN="$DOLLY_BIN" "$RUN_ACTION" 2>"$WORK_DIR/link.log"; then
  fail "symlink destination was unexpectedly accepted"
fi
grep -q "unsafe diagnostic" "$WORK_DIR/link.log" || fail "symlink guard did not run"
cmp "$WORK_DIR/original-stage.json" "$DELIVER_STAGE/stage.json" || fail "stage was modified"
rm "$DELIVER_STAGE/out/doctor.json"
ln "$DELIVER_STAGE/stage.json" "$DELIVER_STAGE/out/validate.json"
if INPUT_PROJECT="$DELIVER_STAGE" INPUT_DOLLY_BIN="$DOLLY_BIN" "$RUN_ACTION" 2>"$WORK_DIR/alias.log"; then
  fail "stage.json alias was unexpectedly accepted"
fi
grep -q "collides" "$WORK_DIR/alias.log" || fail "stage alias guard did not run"
cmp "$WORK_DIR/original-stage.json" "$DELIVER_STAGE/stage.json" || fail "stage was modified"
rm "$DELIVER_STAGE/out/validate.json"
pass "diagnostic destinations protect the spec, stage and symlinks"

GH_OUTPUT_3="${WORK_DIR}/github_output_deliver.txt"
: > "$GH_OUTPUT_3"

env \
  INPUT_PROJECT="$DELIVER_STAGE" \
  INPUT_DOLLY_BIN="$DOLLY_BIN" \
  INPUT_DELIVER_SPEC="$DELIVER_SPEC" \
  INPUT_CUT_SHEET="false" \
  INPUT_STRICT_VALIDATE="true" \
  GITHUB_OUTPUT="$GH_OUTPUT_3" \
  "$RUN_ACTION"

python3 - "$GH_OUTPUT_3" "$DELIVER_STAGE" <<'PY'
import json
import os
import sys

gh_text = open(sys.argv[1], "r", encoding="utf-8").read()
stage_dir = sys.argv[2]

outputs = {}
lines = gh_text.splitlines()
i = 0
while i < len(lines):
    line = lines[i]
    if "<<" in line:
        key, delim = line.split("<<", 1)
        i += 1
        buf = []
        while i < len(lines) and lines[i] != delim:
            buf.append(lines[i])
            i += 1
        outputs[key] = "\n".join(buf)
    else:
        key, val = line.split("=", 1)
        outputs[key] = val
    i += 1

deliver_json = outputs.get("deliver-json-path")
assert deliver_json and os.path.isfile(deliver_json), f"missing deliver-json-path: {deliver_json!r}"
with open(deliver_json, "r", encoding="utf-8") as fh:
    data = json.load(fh)
assert data.get("ok") is True, f"deliver.json not ok: {data}"
assert len(data.get("targets", [])) == 1
target = data["targets"][0]
assert os.path.isfile(target["out_path"]) and os.path.getsize(target["out_path"]) > 0
assert os.path.isfile(target["manifest_path"]) and os.path.getsize(target["manifest_path"]) > 0

artifact_lines = set(outputs.get("artifact-paths", "").splitlines())
assert deliver_json in artifact_lines
assert target["out_path"] in artifact_lines
assert target["manifest_path"] in artifact_lines
from urllib.parse import unquote
sidecar = target["otio_path"]
assert sidecar in artifact_lines
with open(sidecar, encoding="utf-8") as fh:
    timeline = json.load(fh)
audio = [t for t in timeline["tracks"]["children"] if t["kind"] == "Audio"]
assert len(audio) == 1
url = audio[0]["children"][0]["media_reference"]["target_url"]
assert url == "preview%20640.audio/master.wav", url
wav = os.path.join(os.path.dirname(sidecar), unquote(url))
assert wav in artifact_lines and os.path.getsize(wav) > 0, wav
PY
pass "end-to-end deliver-spec mode"

# Regression: deliver target manifest colliding with out/doctor.json must fail before writing doctor.json.
COLLIDE_SPEC="$WORK_DIR/deliver-collide.json"
printf '{"sentinel":true}\n' > "$DELIVER_STAGE/out/doctor.json"
cat > "$COLLIDE_SPEC" <<'JSON'
{
  "targets": [
    {
      "id": "bad",
      "out": "out/bad.mp4",
      "manifest": "out/doctor.json",
      "size": "640x360",
      "dof_taps": 8,
      "frames": "0..12",
      "verify_cues": false
    }
  ]
}
JSON
if env \
  INPUT_PROJECT="$DELIVER_STAGE" \
  INPUT_DOLLY_BIN="$DOLLY_BIN" \
  INPUT_DELIVER_SPEC="$COLLIDE_SPEC" \
  INPUT_CUT_SHEET="false" \
  INPUT_STRICT_VALIDATE="true" \
  GITHUB_OUTPUT="$WORK_DIR/gh-out-collide.txt" \
  "$RUN_ACTION" >/dev/null 2>"$WORK_DIR/collide.log"; then
  fail "deliver target manifest colliding with out/doctor.json should have been rejected"
fi
grep -q "collides" "$WORK_DIR/collide.log" || fail "deliver manifest collision guard did not run"
grep -q '"sentinel":true' "$DELIVER_STAGE/out/doctor.json" || fail "existing out/doctor.json was overwritten before collision guard ran"
pass "deliver target manifest vs doctor.json collision rejected before publishing diagnostics"

echo "==> All Dolly GitHub Action tests passed."
