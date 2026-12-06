#!/usr/bin/env bash
# Capture every view/state of this mock at 1600x960. Usage: ./shoot.sh [name ...]
cd "$(dirname "$0")" && mkdir -p shots
ALL="film-default stage-default passes-default sound-default film-keyframe film-preset film-exporting sound-no-audio"
for vs in ${@:-$ALL}; do v=${vs%%-*}; s=${vs#*-}
  chromium --headless --hide-scrollbars --window-size=1600,960 --virtual-time-budget=3000 --screenshot=shots/$vs.png "file://$PWD/index.html?view=$v&state=$s&chrome=0" >/dev/null 2>&1 || echo "FAILED $vs"
done
