#!/usr/bin/env bash
# Release-binary smoke for `dolly open --record` (Linux + macOS CI).
#
# Usage: record-smoke.sh <dolly-binary> <project-dir>
#
# Checks that a scripted recording produces the expected frames and audio, that a failing
# script exits non-zero without publishing a film, and that neither run touches the project's
# stage.json.
set -euo pipefail

DOLLY="$1"
PROJECT="$2"
WORK="$(mktemp -d "${RUNNER_TEMP:-/tmp}/record-smoke.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

sha() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

STAGE="$PROJECT/stage.json"
BEFORE="$(sha "$STAGE")"

cat >"$WORK/ok.json" <<'JSON'
{
  "width": 640,
  "height": 360,
  "fps": 24,
  "duration_sec": 1.0,
  "events": [
    { "at_frame": 2, "type": "mcp", "tool": "act", "args": { "action": "set_param", "param": "film.vignette", "value": 0.6 } },
    { "at_frame": 6, "type": "human_click", "target": "mode.stage" },
    { "at_frame": 10, "type": "human_key", "key": "z", "mods": ["ctrl"] },
    { "at_frame": 14, "type": "mcp", "tool": "get_stage", "args": {} }
  ]
}
JSON

echo "== happy path"
"$DOLLY" open "$PROJECT" --record "$WORK/ok.json" --out "$WORK/rec.mp4" --audio --log "$WORK/rec.jsonl"

frames="$(ffprobe -v error -select_streams v:0 -count_frames -show_entries stream=nb_read_frames -of csv=p=0 "$WORK/rec.mp4")"
echo "video frames: $frames"
test "$frames" = "24"

video_dur="$(ffprobe -v error -select_streams v:0 -show_entries stream=duration -of csv=p=0 "$WORK/rec.mp4")"
audio_dur="$(ffprobe -v error -select_streams a:0 -show_entries stream=duration -of csv=p=0 "$WORK/rec.mp4")"
echo "video ${video_dur}s, audio ${audio_dur}s"
test -n "$audio_dur"
# Audio must cover the picture without outlasting it (allow AAC priming/frame granularity).
awk -v a="$audio_dur" -v v="$video_dur" 'BEGIN { exit !(a >= v - 0.1 && a <= v + 0.06) }'

test -s "$WORK/rec.jsonl"
test "$(sha "$STAGE")" = "$BEFORE"
test ! -e "$PROJECT/out/report.json"

cat >"$WORK/bad.json" <<'JSON'
{
  "width": 640,
  "height": 360,
  "fps": 24,
  "duration_sec": 0.5,
  "events": [
    { "at_frame": 2, "type": "mcp", "tool": "act", "args": { "action": "set_param", "param": "film.vignette", "value": 0.6 } },
    { "at_frame": 4, "type": "mcp", "tool": "act", "args": { "action": "set_param", "param": "film.not_a_param", "value": 1 } }
  ]
}
JSON

echo "== a failing MCP step must exit non-zero and publish nothing"
if "$DOLLY" open "$PROJECT" --record "$WORK/bad.json" --out "$WORK/bad.mp4" --log "$WORK/bad.jsonl"; then
  echo "expected the failing script to exit non-zero" >&2
  exit 1
fi
test ! -e "$WORK/bad.mp4"
# A failed run leaves --log alone and puts the calls it made in the .failed sibling.
test -s "$WORK/bad.failed.jsonl"
test ! -e "$WORK/bad.jsonl"
test "$(sha "$STAGE")" = "$BEFORE"

echo "record smoke OK"
